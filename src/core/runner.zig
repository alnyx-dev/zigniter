const std = @import("std");
const builtin = @import("builtin");
const engine_mod = @import("engine.zig");
const mojang = @import("mojang.zig");
const java = @import("java.zig");
const auth = @import("auth.zig");
const diagnostics = @import("diagnostics.zig");

pub const classpath_separator = if (builtin.os.tag == .windows) ";" else ":";

const MAX_LOG_LINE_BYTES: usize = 256 * 1024;

pub const RunnerError = error{
    VersionNotPrepared,
    JavaNotFound,
    InvalidUsername,
};

const PlaceholderVars = struct {
    auth_player_name: []const u8,
    version_name: []const u8,
    game_directory: []const u8,
    assets_root: []const u8,
    game_assets: []const u8,
    assets_index_name: []const u8,
    auth_uuid: []const u8,
    auth_access_token: []const u8,
    user_type: []const u8,
    version_type: []const u8,
    natives_directory: []const u8,
    classpath: []const u8,
    library_directory: []const u8 = "",
    resolution_width: ?[]const u8 = null,
    resolution_height: ?[]const u8 = null,
};

pub fn cleanRealPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (builtin.os.tag == .windows) {
        if (std.mem.startsWith(u8, path, "\\\\?\\UNC\\")) {
            return try std.fmt.allocPrint(allocator, "\\\\{s}", .{path[8..]});
        }
        if (std.mem.startsWith(u8, path, "\\\\?\\") and path.len > 6 and path[5] == ':') {
            return try allocator.dupe(u8, path[4..]);
        }
    }
    return try allocator.dupe(u8, path);
}

fn isOfflineToken(token_opt: ?[]const u8) bool {
    const tok = token_opt orelse return true;
    return tok.len == 0 or std.mem.eql(u8, tok, "0");
}

fn appendAuthlibAgentArgs(
    allocator: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    jar_path: []const u8,
    api_url: []const u8,
    prefetched_b64: ?[]const u8,
) !void {
    if (std.mem.indexOfScalar(u8, jar_path, '=') != null) {
        return mojang.Error.UnsafePath;
    }
    try argv.append(allocator, try std.fmt.allocPrint(allocator, "-javaagent:{s}={s}", .{ jar_path, api_url }));
    if (prefetched_b64) |b64| {
        try argv.append(allocator, try std.fmt.allocPrint(
            allocator,
            "-Dauthlibinjector.yggdrasil.prefetched={s}",
            .{b64},
        ));
    }
}

fn expandArg(allocator: std.mem.Allocator, template: []const u8, vars: PlaceholderVars) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < template.len) {
        if (i + 1 < template.len and template[i] == '$' and template[i + 1] == '{') {
            if (std.mem.indexOfScalarPos(u8, template, i + 2, '}')) |end_idx| {
                const key = template[i + 2 .. end_idx];
                const val = lookupVar(key, vars);
                if (val) |v| {
                    try out.appendSlice(allocator, v);
                } else {
                    try out.appendSlice(allocator, template[i .. end_idx + 1]);
                }
                i = end_idx + 1;
                continue;
            }
        }
        try out.append(allocator, template[i]);
        i += 1;
    }

    return try out.toOwnedSlice(allocator);
}

fn lookupVar(key: []const u8, vars: PlaceholderVars) ?[]const u8 {
    if (std.mem.eql(u8, key, "auth_player_name")) return vars.auth_player_name;
    if (std.mem.eql(u8, key, "version_name")) return vars.version_name;
    if (std.mem.eql(u8, key, "game_directory")) return vars.game_directory;
    if (std.mem.eql(u8, key, "assets_root")) return vars.assets_root;
    if (std.mem.eql(u8, key, "game_assets")) return vars.game_assets;
    if (std.mem.eql(u8, key, "assets_index_name")) return vars.assets_index_name;
    if (std.mem.eql(u8, key, "auth_uuid")) return vars.auth_uuid;
    if (std.mem.eql(u8, key, "auth_access_token")) return vars.auth_access_token;
    if (std.mem.eql(u8, key, "auth_session")) return vars.auth_access_token;
    if (std.mem.eql(u8, key, "user_properties")) return "{}";
    if (std.mem.eql(u8, key, "clientid")) return "0";
    if (std.mem.eql(u8, key, "auth_xuid")) return "0";
    if (std.mem.eql(u8, key, "user_type")) return vars.user_type;
    if (std.mem.eql(u8, key, "version_type")) return vars.version_type;
    if (std.mem.eql(u8, key, "natives_directory")) return vars.natives_directory;
    if (std.mem.eql(u8, key, "launcher_name")) return "Zigniter";
    if (std.mem.eql(u8, key, "launcher_version")) return @import("build_options").version;
    if (std.mem.eql(u8, key, "classpath")) return vars.classpath;
    if (std.mem.eql(u8, key, "library_directory")) return vars.library_directory;
    if (std.mem.eql(u8, key, "classpath_separator")) return classpath_separator;
    if (std.mem.eql(u8, key, "resolution_width")) return vars.resolution_width;
    if (std.mem.eql(u8, key, "resolution_height")) return vars.resolution_height;
    return null;
}

fn appendUserArgs(a: std.mem.Allocator, argv: *std.ArrayList([]const u8), args: ?[]const []const u8, vars: PlaceholderVars) !void {
    for (args orelse &.{}) |arg| try argv.append(a, try expandArg(a, arg, vars));
}

fn appendJsonArgs(
    allocator: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    arr_val: std.json.Value,
    vars: PlaceholderVars,
) !void {
    if (arr_val != .array) return;

    for (arr_val.array.items) |item| {
        switch (item) {
            .string => |s| {
                try argv.append(allocator, try expandArg(allocator, s, vars));
            },
            .object => |obj| {
                if (obj.get("rules")) |rules_v| {
                    if (!mojang.isLaunchRuleAllowed(rules_v, vars.resolution_width != null and vars.resolution_height != null)) continue;
                }
                const val_v = obj.get("value") orelse continue;
                switch (val_v) {
                    .string => |s| {
                        try argv.append(allocator, try expandArg(allocator, s, vars));
                    },
                    .array => |sub_arr| {
                        for (sub_arr.items) |sub_item| {
                            if (sub_item == .string) {
                                try argv.append(allocator, try expandArg(allocator, sub_item.string, vars));
                            }
                        }
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
}

fn emitLogLine(
    io: std.Io,
    eng: *const engine_mod.Engine,
    mutex: *std.Io.Mutex,
    ring: ?*diagnostics.LogRing,
    buf: *std.ArrayList(u8),
) void {
    const line = std.mem.trimEnd(u8, buf.items, "\r");
    mutex.lockUncancelable(io);
    if (ring) |r| r.push(line);
    eng.emit(.{ .type = .game_log, .text = line });
    mutex.unlock(io);
    buf.clearRetainingCapacity();
}

fn streamLines(
    file: std.Io.File,
    io: std.Io,
    eng: *const engine_mod.Engine,
    mutex: *std.Io.Mutex,
    ring: ?*diagnostics.LogRing,
) void {
    var read_buf: [4096]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    const reader = &fr.interface;

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(eng.allocator);

    while (true) {
        var chunk: [1024]u8 = undefined;
        const n = reader.readSliceShort(&chunk) catch break;
        if (n == 0) break;

        for (chunk[0..n]) |byte| {
            if (byte == '\n') {
                emitLogLine(io, eng, mutex, ring, &line_buf);
            } else {
                // Only flush on a UTF-8 lead byte boundary so multi-byte codepoints are not split.
                if (line_buf.items.len >= MAX_LOG_LINE_BYTES and (byte & 0xC0) != 0x80) {
                    emitLogLine(io, eng, mutex, ring, &line_buf);
                }
                line_buf.append(eng.allocator, byte) catch {
                    emitLogLine(io, eng, mutex, ring, &line_buf);
                    line_buf.append(eng.allocator, byte) catch {};
                };
            }
        }
    }

    if (line_buf.items.len > 0) {
        emitLogLine(io, eng, mutex, ring, &line_buf);
    }
}

fn appendJvmLaunchArgs(
    a: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    meta: mojang.VersionMeta,
    vars: PlaceholderVars,
    abs_natives: []const u8,
    classpath: []const u8,
) !void {
    const jvm_args_start = argv.items.len;
    if (meta.arguments) |args_val| {
        if (args_val == .object) {
            if (args_val.object.get("jvm")) |jvm_args| {
                try appendJsonArgs(a, argv, jvm_args, vars);
            }
        }
    }

    var has_cp = false;
    var has_lib_path = false;
    var has_first_thread = false;
    for (argv.items[jvm_args_start..]) |arg| {
        if (std.mem.eql(u8, arg, "-cp") or
            std.mem.eql(u8, arg, "-classpath") or
            std.mem.eql(u8, arg, "--class-path") or
            std.mem.startsWith(u8, arg, "--class-path="))
        {
            has_cp = true;
        } else if (std.mem.startsWith(u8, arg, "-Djava.library.path=")) {
            has_lib_path = true;
        } else if (std.mem.eql(u8, arg, "-XstartOnFirstThread")) {
            has_first_thread = true;
        }
    }

    if (builtin.os.tag == .macos and !has_first_thread) {
        try argv.append(a, "-XstartOnFirstThread");
    }
    if (!has_lib_path) {
        try argv.append(a, try std.fmt.allocPrint(a, "-Djava.library.path={s}", .{abs_natives}));
    }
    if (!has_cp) {
        try argv.append(a, "-cp");
        try argv.append(a, classpath);
    }
}

pub fn launch(eng: *engine_mod.Engine, opts: engine_mod.LaunchOptions) !void {
    try launchInternal(eng, opts, true);
}

pub fn launchInternal(eng: *engine_mod.Engine, opts: engine_mod.LaunchOptions, reset_cancel: bool) !void {
    const io = eng.io();

    if (!mojang.isSafeVersionId(opts.version_id)) return mojang.Error.UnsafePath;
    if (opts.username.len == 0) return RunnerError.InvalidUsername;

    if (reset_cancel) eng.resetCancel();
    if (eng.isCancelled()) return error.Canceled;

    var arena: std.heap.ArenaAllocator = .init(eng.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const normalized_uuid = try auth.formatDashedUuid(a, opts.uuid);

    var authlib_jar_owned: ?[]u8 = null;
    defer if (authlib_jar_owned) |p| eng.allocator.free(p);

    var authlib_abs_jar: ?[]const u8 = null;
    var authlib_api_url: ?[]const u8 = null;
    var authlib_prefetched_b64: ?[]const u8 = null;

    if (opts.custom_auth_url) |raw_auth_url| {
        if (raw_auth_url.len > 0) {
            const resolved_url = if (opts.offline)
                try auth.normalizeAuthServerUrl(a, raw_auth_url)
            else
                auth.resolveAuthlibApiUrlWithCancel(a, io, raw_auth_url, &eng.cancelled) catch |err| switch (err) {
                    error.UnsafeAuthUrl, error.Canceled => return err,
                    else => try auth.normalizeAuthServerUrl(a, raw_auth_url),
                };
            authlib_api_url = resolved_url;
            authlib_jar_owned = if (opts.offline)
                try auth.ensureAuthlibInjectorCached(eng)
            else
                try auth.ensureAuthlibInjector(eng);
            authlib_abs_jar = try cleanRealPath(
                a,
                try std.Io.Dir.cwd().realPathFileAlloc(io, authlib_jar_owned.?, a),
            );
            authlib_prefetched_b64 = auth.ensurePrefetchedMetadataB64WithCancel(
                a,
                io,
                eng.root_dir,
                resolved_url,
                opts.offline,
                &eng.cancelled,
            );
        }
    }

    if (eng.isCancelled()) return error.Canceled;

    var actual_version_id = opts.version_id;
    if (std.mem.eql(u8, opts.version_id, "latest") or std.mem.eql(u8, opts.version_id, "snapshot")) {
        const alias_path = try std.fmt.allocPrint(a, "{s}/versions/.alias_{s}", .{ eng.root_dir, opts.version_id });
        const cached_id = std.Io.Dir.cwd().readFileAlloc(io, alias_path, a, .limited(128)) catch null;

        if (cached_id) |cached| {
            const trimmed = std.mem.trimEnd(u8, cached, "\r\n ");
            if (trimmed.len > 0 and mojang.isSafeVersionId(trimmed)) {
                actual_version_id = trimmed;
            } else {
                return RunnerError.VersionNotPrepared;
            }
        } else if (opts.offline) {
            const manifest = mojang.readCachedManifest(a, io, eng.root_dir) catch return RunnerError.VersionNotPrepared;
            const entry = manifest.value.findVersion(opts.version_id) orelse return mojang.Error.VersionNotFound;
            if (!mojang.isSafeVersionId(entry.id)) return mojang.Error.UnsafePath;
            actual_version_id = entry.id;
        } else {
            const manifest = mojang.ensureManifest(a, io, eng.root_dir) catch return RunnerError.VersionNotPrepared;
            const entry = manifest.value.findVersion(opts.version_id) orelse return mojang.Error.VersionNotFound;
            if (!mojang.isSafeVersionId(entry.id)) return mojang.Error.UnsafePath;
            actual_version_id = entry.id;
        }
    }

    if (eng.isCancelled()) return error.Canceled;

    try std.Io.Dir.cwd().createDirPath(io, eng.root_dir);
    try std.Io.Dir.cwd().createDirPath(io, opts.instance_dir);

    const abs_root = try cleanRealPath(a, try std.Io.Dir.cwd().realPathFileAlloc(io, eng.root_dir, a));
    const abs_instance = try cleanRealPath(a, try std.Io.Dir.cwd().realPathFileAlloc(io, opts.instance_dir, a));

    const natives_rel = try std.fmt.allocPrint(a, "{s}/versions/{s}/natives", .{ abs_root, actual_version_id });
    try std.Io.Dir.cwd().createDirPath(io, natives_rel);
    const abs_natives = try cleanRealPath(a, try std.Io.Dir.cwd().realPathFileAlloc(io, natives_rel, a));

    const resolved = mojang.resolveVersionChain(a, io, abs_root, actual_version_id, false) catch |err| switch (err) {
        error.VersionNotFound => return RunnerError.VersionNotPrepared,
        else => return err,
    };
    const meta = resolved.meta;

    // Legacy map_to_resources indexes require a resources directory in each instance.
    if (mojang.readAssetIndexFile(a, io, abs_root, meta.assetIndex.?.id)) |asset_index| {
        defer asset_index.deinit(a);
        if (asset_index.map_to_resources) {
            eng.emitStage("Materializing legacy resource assets");
            const resources_dir = try std.fmt.allocPrint(a, "{s}/resources", .{abs_instance});
            try mojang.materializeAssets(a, io, abs_root, asset_index, resources_dir);
        }
    } else |_| {}

    var cp_buf: std.ArrayList(u8) = .empty;
    var seen_cp: std.StringHashMapUnmanaged(void) = .empty;

    for (meta.libraries) |lib| {
        if (!mojang.isLibraryAllowed(lib)) continue;

        const art = try mojang.libraryArtifact(a, lib) orelse continue;
        const rel_path = art.path.?;

        const lib_abs = try std.fmt.allocPrint(a, "{s}/libraries/{s}", .{ abs_root, rel_path });
        const gop = try seen_cp.getOrPut(a, lib_abs);
        if (gop.found_existing) continue;

        if (std.Io.Dir.cwd().openFile(io, lib_abs, .{ .mode = .read_only })) |lf| {
            lf.close(io);
        } else |_| {
            return RunnerError.VersionNotPrepared;
        }

        if (cp_buf.items.len > 0) try cp_buf.appendSlice(a, classpath_separator);
        try cp_buf.appendSlice(a, lib_abs);
    }

    const client_abs = try std.fmt.allocPrint(a, "{s}/versions/{s}/{s}.jar", .{ abs_root, resolved.jar_id, resolved.jar_id });
    if (std.Io.Dir.cwd().openFile(io, client_abs, .{ .mode = .read_only })) |cf| {
        cf.close(io);
    } else |_| {
        return RunnerError.VersionNotPrepared;
    }
    if (cp_buf.items.len > 0) try cp_buf.appendSlice(a, classpath_separator);
    try cp_buf.appendSlice(a, client_abs);

    const assets_abs = try std.fmt.allocPrint(a, "{s}/assets", .{abs_root});
    const game_assets_abs = try std.fmt.allocPrint(a, "{s}/assets/virtual/legacy", .{abs_root});

    const offline = isOfflineToken(opts.access_token);
    const user_type = if (authlib_api_url != null)
        "mojang"
    else if (offline)
        "legacy"
    else
        "msa";

    const has_resolution = (opts.window_width orelse 0) > 0 and (opts.window_height orelse 0) > 0;
    const vars: PlaceholderVars = .{
        .auth_player_name = opts.username,
        .version_name = meta.id,
        .game_directory = abs_instance,
        .assets_root = assets_abs,
        .game_assets = game_assets_abs,
        .assets_index_name = meta.assetIndex.?.id,
        .auth_uuid = normalized_uuid,
        .auth_access_token = if (offline) "0" else opts.access_token.?,
        .user_type = user_type,
        .version_type = meta.type orelse "release",
        .natives_directory = abs_natives,
        .classpath = cp_buf.items,
        .library_directory = try std.fmt.allocPrint(a, "{s}/libraries", .{abs_root}),
        .resolution_width = if (has_resolution) try std.fmt.allocPrint(a, "{d}", .{opts.window_width.?}) else null,
        .resolution_height = if (has_resolution) try std.fmt.allocPrint(a, "{d}", .{opts.window_height.?}) else null,
    };

    const env_map = opts.environ_map orelse eng.environ_map;
    const explicit_java: ?[]const u8 = if (opts.java_path) |jp| blk: {
        if (jp.len == 0) break :blk null;
        if (!std.Io.Dir.path.isAbsolute(jp) and std.mem.indexOfAny(u8, jp, "/\\") != null) {
            const real = std.Io.Dir.cwd().realPathFileAlloc(io, jp, a) catch return RunnerError.JavaNotFound;
            break :blk try cleanRealPath(a, real);
        }
        break :blk jp;
    } else null;
    const java_info = meta.javaVersion orelse mojang.JavaVersionInfo{};
    const managed_java = if (explicit_java == null)
        java.findInstalledExecutable(a, io, abs_root, java_info)
    else
        null;
    const system_java = if (explicit_java == null and managed_java == null)
        java.findSystemJava(a, io, env_map, java_info.majorVersion)
    else
        null;
    const java_exe = explicit_java orelse managed_java orelse system_java orelse return RunnerError.JavaNotFound;

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, java_exe);

    if (authlib_abs_jar) |jar_path| {
        try appendAuthlibAgentArgs(a, &argv, jar_path, authlib_api_url.?, authlib_prefetched_b64);
    }

    var has_user_xmx = false;
    var has_user_xms = false;
    for (opts.jvm_args orelse &.{}) |arg| {
        if (std.mem.startsWith(u8, arg, "-Xmx")) has_user_xmx = true;
        if (std.mem.startsWith(u8, arg, "-Xms")) has_user_xms = true;
    }

    const ram_mb = if (opts.ram_mb == 0) 4096 else opts.ram_mb;
    const xms_mb = @min(ram_mb, 512);
    if (!has_user_xmx) try argv.append(a, try std.fmt.allocPrint(a, "-Xmx{d}M", .{ram_mb}));
    if (!has_user_xms) try argv.append(a, try std.fmt.allocPrint(a, "-Xms{d}M", .{xms_mb}));
    try argv.append(a, "-Dfile.encoding=UTF-8");
    try argv.append(a, "-Dlog4j2.formatMsgNoLookups=true");

    if (meta.logging) |log_cfg| {
        if (log_cfg.client) |cl| {
            if (mojang.isSafeVersionId(cl.file.id)) {
                const log_abs = try std.fmt.allocPrint(a, "{s}/assets/log_configs/{s}", .{ abs_root, cl.file.id });
                if (std.Io.Dir.cwd().openFile(io, log_abs, .{ .mode = .read_only })) |lf| {
                    lf.close(io);
                    if (std.mem.indexOf(u8, cl.argument, "${path}")) |pos| {
                        const expanded = try std.fmt.allocPrint(a, "{s}{s}{s}", .{
                            cl.argument[0..pos],
                            log_abs,
                            cl.argument[pos + 7 ..],
                        });
                        try argv.append(a, expanded);
                    }
                } else |_| {}
            }
        }
    }

    try appendJvmLaunchArgs(a, &argv, meta, vars, abs_natives, cp_buf.items);

    try appendUserArgs(a, &argv, opts.jvm_args, vars);
    try argv.append(a, meta.mainClass.?);

    if (meta.minecraftArguments) |legacy_args| {
        var it = std.mem.tokenizeScalar(u8, legacy_args, ' ');
        while (it.next()) |tok| {
            try argv.append(a, try expandArg(a, tok, vars));
        }
        if (has_resolution) {
            try argv.appendSlice(a, &.{ "--width", vars.resolution_width.?, "--height", vars.resolution_height.? });
        }
    }

    if (meta.arguments) |args_val| {
        if (args_val == .object) {
            if (args_val.object.get("game")) |game_args| {
                try appendJsonArgs(a, &argv, game_args, vars);
            }
        }
    }
    try appendUserArgs(a, &argv, opts.game_args, vars);

    if (eng.isCancelled()) return error.Canceled;

    const stage_msg = try std.fmt.allocPrint(
        a,
        "Launching {s} (Java {d} via {s}, RAM {d} MB)",
        .{ meta.id, meta.requiredJavaMajor(), java_exe, ram_mb },
    );
    eng.emitStage(stage_msg);

    const launch_start_sec = std.Io.Timestamp.now(io, .real).toSeconds();
    var log_ring = diagnostics.LogRing.init(eng.allocator);
    defer log_ring.deinit();

    const exit_code = runJavaProcessWithRing(eng, argv.items, abs_instance, env_map, &log_ring) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied => {
            if (std.Io.Dir.path.isAbsolute(java_exe)) {
                if (std.Io.Dir.cwd().openFile(io, java_exe, .{ .mode = .read_only })) |jf| {
                    jf.close(io);
                    return err;
                } else |_| return RunnerError.JavaNotFound;
            }
            return RunnerError.JavaNotFound;
        },
        else => return err,
    };

    if (exit_code != 0) {
        if (diagnostics.diagnoseLaunchFailure(a, io, abs_instance, exit_code, ram_mb, launch_start_sec, &log_ring)) |diag| {
            if (diagnostics.formatJson(a, diag)) |diag_json| {
                eng.emit(.{ .type = .crash_report, .code = exit_code, .text = diag_json });
            } else |_| {}
        } else |_| {}
    }

    eng.emit(.{ .type = .exit, .code = exit_code });
}

pub fn runJavaProcess(
    eng: *engine_mod.Engine,
    argv: []const []const u8,
    cwd: []const u8,
    env_map: ?*const std.process.Environ.Map,
) !i32 {
    return try runJavaProcessWithRing(eng, argv, cwd, env_map, null);
}

fn runJavaProcessWithRing(
    eng: *engine_mod.Engine,
    argv: []const []const u8,
    cwd: []const u8,
    env_map: ?*const std.process.Environ.Map,
    ring: ?*diagnostics.LogRing,
) !i32 {
    const io = eng.io();
    if (eng.isCancelled()) return error.Canceled;
    const curseforge_key = "CURSEFORGE_API_KEY";
    var child_env: ?std.process.Environ.Map = null;
    defer if (child_env) |*env| env.deinit();
    if (env_map) |env| {
        if (env.contains(curseforge_key)) {
            child_env = try env.clone(eng.allocator);
            _ = child_env.?.swapRemove(curseforge_key);
        }
    }
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = if (child_env) |*env| env else env_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });

    var waited = false;
    eng.setActiveChild(&child);
    errdefer if (!waited) {
        eng.setActiveChild(null);
        if (child.id != null) child.kill(io);
        if (child.id != null) _ = child.wait(io) catch {};
    };

    var log_mutex: std.Io.Mutex = .init;
    var group: std.Io.Group = .init;
    defer group.cancel(io);

    if (child.stdout) |out_file| {
        group.async(io, streamLines, .{ out_file, io, eng, &log_mutex, ring });
    }
    if (child.stderr) |err_file| {
        group.async(io, streamLines, .{ err_file, io, eng, &log_mutex, ring });
    }

    try group.await(io);

    // Prevent cancel() from using the process handle once wait() takes ownership.
    eng.setActiveChild(null);
    waited = true;
    if (child.id == null) return error.Canceled;
    const term = try child.wait(io);

    const exit_code: i32 = switch (term) {
        .exited => |c| @intCast(c),
        .signal => |s| -@as(i32, @intCast(@backingInt(s))),
        else => -1,
    };

    if (eng.isCancelled()) return error.Canceled;
    return exit_code;
}

test "expandArg replaces modern and legacy placeholders" {
    const vars: PlaceholderVars = .{
        .auth_player_name = "Alex",
        .version_name = "26.3",
        .game_directory = "D:/mc",
        .assets_root = "D:/assets",
        .game_assets = "D:/assets/virtual/legacy",
        .assets_index_name = "34",
        .auth_uuid = "1234",
        .auth_access_token = "0",
        .user_type = "legacy",
        .version_type = "release",
        .natives_directory = "D:/natives",
        .classpath = "a.jar;b.jar",
    };

    const res = try expandArg(std.testing.allocator, "-Djava.library.path=${natives_directory}", vars);
    defer std.testing.allocator.free(res);
    try std.testing.expectEqualStrings("-Djava.library.path=D:/natives", res);

    const props = try expandArg(std.testing.allocator, "${user_properties}", vars);
    defer std.testing.allocator.free(props);
    try std.testing.expectEqualStrings("{}", props);

    const ga = try expandArg(std.testing.allocator, "${game_assets}", vars);
    defer std.testing.allocator.free(ga);
    try std.testing.expectEqualStrings("D:/assets/virtual/legacy", ga);

    const sess = try expandArg(std.testing.allocator, "${auth_session}", vars);
    defer std.testing.allocator.free(sess);
    try std.testing.expectEqualStrings("0", sess);
}

test "isOfflineToken treats null, empty and zero as offline" {
    try std.testing.expect(isOfflineToken(null));
    try std.testing.expect(isOfflineToken(""));
    try std.testing.expect(isOfflineToken("0"));
    try std.testing.expect(!isOfflineToken("eyJhbGciOi..."));
}

test "appendAuthlibAgentArgs formats javaagent and prefetched JVM flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var argv: std.ArrayList([]const u8) = .empty;
    try appendAuthlibAgentArgs(
        a,
        &argv,
        "C:/cache/authlib-injector.jar",
        "https://account.ely.by/api/authlib-injector",
        "eyJtZXRhIjp7fX0=",
    );

    try std.testing.expectEqual(@as(usize, 2), argv.items.len);
    try std.testing.expectEqualStrings(
        "-javaagent:C:/cache/authlib-injector.jar=https://account.ely.by/api/authlib-injector",
        argv.items[0],
    );
    try std.testing.expectEqualStrings(
        "-Dauthlibinjector.yggdrasil.prefetched=eyJtZXRhIjp7fX0=",
        argv.items[1],
    );
}

test "custom resolution rules and user JVM args expand without splitting values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    var vars: PlaceholderVars = .{
        .auth_player_name = "Player",
        .version_name = "example",
        .game_directory = "/game dir",
        .assets_root = "/assets",
        .game_assets = "/assets",
        .assets_index_name = "index",
        .auth_uuid = "uuid",
        .auth_access_token = "0",
        .user_type = "legacy",
        .version_type = "release",
        .natives_directory = "/natives",
        .classpath = "example.jar",
        .library_directory = "/shared root/libraries",
    };
    const rule = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\[{"rules":[{"action":"allow","features":{"has_custom_resolution":true}}],
        \\  "value":["--width","${resolution_width}","--height","${resolution_height}"]}]
    , .{});
    try appendJsonArgs(a, &argv, rule, vars);
    try std.testing.expectEqual(@as(usize, 0), argv.items.len);
    vars.resolution_width = "1280";
    vars.resolution_height = "720";
    try appendJsonArgs(a, &argv, rule, vars);
    try appendUserArgs(a, &argv, &.{"-Dpaths=${library_directory}${classpath_separator}${game_directory}"}, vars);
    try std.testing.expectEqual(@as(usize, 5), argv.items.len);
    try std.testing.expectEqualStrings("1280", argv.items[1]);
    try std.testing.expectEqualStrings("720", argv.items[3]);
    try std.testing.expectEqualStrings("-Dpaths=/shared root/libraries" ++ classpath_separator ++ "/game dir", argv.items[4]);
}

test "appendJvmLaunchArgs adds missing classpath and library path for partial jvm arguments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const vars: PlaceholderVars = .{
        .auth_player_name = "Player",
        .version_name = "legacy-fabric",
        .game_directory = "/game",
        .assets_root = "/assets",
        .game_assets = "/assets",
        .assets_index_name = "1.12",
        .auth_uuid = "uuid",
        .auth_access_token = "0",
        .user_type = "legacy",
        .version_type = "release",
        .natives_directory = "/natives",
        .classpath = "a.jar;b.jar",
    };

    const meta = try std.json.parseFromSliceLeaky(mojang.VersionMeta, a,
        \\{"id":"legacy-fabric","arguments":{"jvm":["-DFabricMcEmu=main"]}}
    , .{});

    var argv: std.ArrayList([]const u8) = .empty;
    try appendJvmLaunchArgs(a, &argv, meta, vars, "/natives", "a.jar;b.jar");

    try std.testing.expectEqualStrings("-DFabricMcEmu=main", argv.items[0]);
    var saw_lib_path = false;
    var saw_cp = false;
    for (argv.items, 0..) |arg, idx| {
        if (std.mem.eql(u8, arg, "-Djava.library.path=/natives")) saw_lib_path = true;
        if (std.mem.eql(u8, arg, "-cp") and idx + 1 < argv.items.len and
            std.mem.eql(u8, argv.items[idx + 1], "a.jar;b.jar"))
        {
            saw_cp = true;
        }
    }
    try std.testing.expect(saw_lib_path);
    try std.testing.expect(saw_cp);
}
