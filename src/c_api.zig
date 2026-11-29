const std = @import("std");
const builtin = @import("builtin");
const zigniter = @import("zigniter");

const use_safe_alloc = switch (builtin.mode) {
    .debug, .safe => true,
    .fast, .small => false,
};

const CEvent = extern struct {
    type: zigniter.EventType,
    current: u64,
    total: u64,
    code: i32,
    text: ?[*]const u8,
    text_len: usize,
};

const CEventCallback = ?*const fn (event: *const CEvent, userdata: ?*anyopaque) callconv(.c) void;

const CConfig = extern struct {
    root_dir: ?[*:0]const u8,
    max_concurrent_downloads: u32,
    on_event: CEventCallback,
    userdata: ?*anyopaque,
};

const CLaunchOptions = extern struct {
    instance_dir: ?[*:0]const u8,
    version_id: ?[*:0]const u8,
    username: ?[*:0]const u8,
    uuid: ?[*:0]const u8,
    access_token: ?[*:0]const u8,
    custom_auth_url: ?[*:0]const u8,
    ram_mb: u32,
    java_path: ?[*:0]const u8,
};

const CAuthAccount = extern struct {
    provider: c_int,
    username: ?[*:0]u8,
    uuid: ?[*:0]u8,
    access_token: ?[*:0]u8,
    refresh_token: ?[*:0]u8,
    custom_auth_url: ?[*:0]u8,
    expires_at: i64,
};

const EngineWrapper = struct {
    safe_alloc: if (use_safe_alloc) std.heap.SafeAllocator else void,
    engine: *zigniter.Engine,
    environ_map: std.process.Environ.Map,
    c_callback: CEventCallback,
    c_userdata: ?*anyopaque,
};

fn buildHostEnvironMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    if (builtin.os.tag == .windows) {
        var map: std.process.Environ.Map = .init(allocator);
        errdefer map.deinit();

        const win = struct {
            extern "kernel32" fn GetEnvironmentStringsW() callconv(.winapi) ?[*:0]u16;
            extern "kernel32" fn FreeEnvironmentStringsW(lpszEnvironmentBlock: [*:0]u16) callconv(.winapi) i32;
        };

        const block = win.GetEnvironmentStringsW() orelse return map;
        defer _ = win.FreeEnvironmentStringsW(block);

        var ptr: [*]const u16 = block;
        while (ptr[0] != 0) {
            const wslice = std.mem.sliceTo(ptr, 0);
            ptr += wslice.len + 1;

            const utf8 = std.unicode.utf16LeToUtf8Alloc(allocator, wslice) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer allocator.free(utf8);

            if (utf8.len == 0 or utf8[0] == '=') continue;
            if (std.mem.indexOfScalar(u8, utf8, '=')) |eq_idx| {
                const key = utf8[0..eq_idx];
                const val = utf8[eq_idx + 1 ..];
                try map.put(key, val);
            }
        }
        return map;
    } else if (builtin.os.tag == .macos) {
        const darwin_env = struct {
            extern "c" fn _NSGetEnviron() ?*[*:null]const ?[*:0]const u8;
        };
        const ptr = darwin_env._NSGetEnviron() orelse return .init(allocator);
        const env: std.process.Environ = .{
            .block = .{ .slice = std.mem.sliceTo(ptr.*, null) },
        };
        return try env.createMap(allocator);
    } else {
        const posix_env = struct {
            extern "c" const environ: ?[*:null]const ?[*:0]const u8;
        };
        const ptr = posix_env.environ orelse return .init(allocator);
        const env: std.process.Environ = .{
            .block = .{ .slice = std.mem.sliceTo(ptr, null) },
        };
        return try env.createMap(allocator);
    }
}

fn bridgeEvent(event: zigniter.Event, userdata: ?*anyopaque) void {
    const wrapper: *EngineWrapper = @ptrCast(@alignCast(userdata orelse return));
    const cb = wrapper.c_callback orelse return;

    const c_ev: CEvent = .{
        .type = event.type,
        .current = event.current,
        .total = event.total,
        .code = event.code,
        .text = if (event.text.len == 0) null else event.text.ptr,
        .text_len = event.text.len,
    };
    cb(&c_ev, wrapper.c_userdata);
}

fn mapErrorCode(err: anyerror, fallback: i32) i32 {
    return switch (err) {
        error.InvalidUsername => -5,
        error.Canceled => -13,
        error.ManifestFetchFailed => -14,
        error.VersionNotFound => -15,
        error.VersionNotPrepared => -16,
        error.JavaNotFound => -17,
        error.Sha1Mismatch => -18,
        error.Sha256Mismatch => -19,
        error.SizeMismatch => -20,
        error.UnsafePath, error.UnsafeAuthUrl => -21,
        error.AuthFailed,
        error.XboxAccountMissing,
        error.XboxLiveUnavailable,
        error.XboxAdultVerificationRequired,
        error.XboxChildAccountRestricted,
        error.InvalidAppRegistration,
        error.InvalidAuthResponse,
        error.NoProfileSelected,
        error.InvalidUuid,
        => -22,
        error.AuthDeclined => -23,
        error.AuthExpired => -24,
        error.MinecraftNotOwned => -25,
        error.MinecraftProfileMissing => -26,
        error.AuthlibInjectorFailed => -27,
        error.InvalidMavenCoordinate => -2,
        error.UnsupportedGameVersion, error.LoaderVersionNotFound => -28,
        error.InvalidInstance, error.InstanceAlreadyExists => -29,
        error.Sha512Mismatch => -30,
        error.InvalidMrpack,
        error.UnsupportedMrpackFormat,
        error.MrpackMissingMinecraft,
        error.MrpackMultipleLoaders,
        => -31,
        error.ModrinthProjectNotFound,
        error.ModrinthVersionNotFound,
        error.IncompatibleModDependency,
        error.InvalidModrinthResponse,
        error.CyclicModDependency,
        error.UnsafeDownloadUrl,
        => -32,
        else => fallback,
    };
}

fn dupeCString(s: []const u8) ![*:0]u8 {
    const duped = try std.heap.c_allocator.dupeSentinel(u8, s, 0);
    return duped.ptr;
}

fn zeroAuthAccount(out: *CAuthAccount) void {
    out.* = .{
        .provider = @backingInt(zigniter.AuthProvider.offline),
        .username = null,
        .uuid = null,
        .access_token = null,
        .refresh_token = null,
        .custom_auth_url = null,
        .expires_at = 0,
    };
}

fn populateCAuthAccount(out: *CAuthAccount, acc: zigniter.Account) !void {
    zeroAuthAccount(out);
    out.provider = @backingInt(acc.provider);
    out.expires_at = acc.expires_at;
    errdefer zigniter_free_auth_account(out);

    out.username = try dupeCString(acc.username);
    out.uuid = try dupeCString(acc.uuid);
    out.access_token = try dupeCString(acc.access_token);
    if (acc.refresh_token) |rt| out.refresh_token = try dupeCString(rt);
    if (acc.custom_auth_url) |u| out.custom_auth_url = try dupeCString(u);
}

fn createWrapper(cfg: *const CConfig, root_dir: []const u8) !*EngineWrapper {
    const wrapper = try std.heap.c_allocator.create(EngineWrapper);
    errdefer std.heap.c_allocator.destroy(wrapper);

    wrapper.c_callback = cfg.on_event;
    wrapper.c_userdata = cfg.userdata;

    const alloc = if (use_safe_alloc) blk: {
        wrapper.safe_alloc = .init(std.heap.c_allocator, .{});
        break :blk wrapper.safe_alloc.allocator();
    } else std.heap.c_allocator;

    errdefer if (use_safe_alloc) {
        _ = wrapper.safe_alloc.deinit();
    };

    wrapper.environ_map = buildHostEnvironMap(alloc) catch std.process.Environ.Map.init(alloc);
    errdefer wrapper.environ_map.deinit();

    wrapper.engine = try zigniter.Engine.init(alloc, .{
        .root_dir = root_dir,
        .max_concurrent_downloads = cfg.max_concurrent_downloads,
        .on_event = bridgeEvent,
        .userdata = wrapper,
        .environ_map = &wrapper.environ_map,
    });

    return wrapper;
}

export fn zigniter_create(config: ?*const CConfig) callconv(.c) ?*EngineWrapper {
    const cfg = config orelse return null;
    const root_dir_c = cfg.root_dir orelse return null;
    const root_dir = std.mem.span(root_dir_c);
    if (root_dir.len == 0) return null;

    return createWrapper(cfg, root_dir) catch return null;
}

fn destroyWrapper(wrapper: *EngineWrapper) usize {
    wrapper.engine.deinit();
    wrapper.environ_map.deinit();
    const leaks = if (use_safe_alloc) wrapper.safe_alloc.deinit() else 0;
    std.heap.c_allocator.destroy(wrapper);
    return leaks;
}

export fn zigniter_destroy(wrapper_opt: ?*EngineWrapper) callconv(.c) void {
    const wrapper = wrapper_opt orelse return;
    const leaks = destroyWrapper(wrapper);
    if (leaks != 0) std.log.err("Zigniter C-API detected {d} leaked allocations", .{leaks});
}

export fn zigniter_cancel(wrapper_opt: ?*EngineWrapper) callconv(.c) void {
    const wrapper = wrapper_opt orelse return;
    wrapper.engine.cancel();
}

export fn zigniter_prepare_version(wrapper_opt: ?*EngineWrapper, version_id_c: ?[*:0]const u8) callconv(.c) i32 {
    const wrapper = wrapper_opt orelse return -1;
    const ver = version_id_c orelse return emitInvalidArg(wrapper, -4, "InvalidVersionId");
    const ver_slice = std.mem.span(ver);
    if (ver_slice.len == 0) return emitInvalidArg(wrapper, -4, "InvalidVersionId");

    wrapper.engine.prepareVersion(ver_slice) catch |err| {
        const code = mapErrorCode(err, -10);
        wrapper.engine.emit(.{
            .type = .err,
            .code = code,
            .text = @errorName(err),
        });
        return code;
    };
    return 0;
}

export fn zigniter_launch(wrapper_opt: ?*EngineWrapper, opts_opt: ?*const CLaunchOptions) callconv(.c) i32 {
    const wrapper = wrapper_opt orelse return -1;
    const opts = opts_opt orelse return emitInvalidArg(wrapper, -2, "NullOptions");

    const inst = opts.instance_dir orelse return emitInvalidArg(wrapper, -3, "InvalidInstanceDir");
    const ver = opts.version_id orelse return emitInvalidArg(wrapper, -4, "InvalidVersionId");
    const user = opts.username orelse return emitInvalidArg(wrapper, -5, "InvalidUsername");

    const inst_slice = std.mem.span(inst);
    if (inst_slice.len == 0) return emitInvalidArg(wrapper, -3, "InvalidInstanceDir");
    const ver_slice = std.mem.span(ver);
    if (ver_slice.len == 0) return emitInvalidArg(wrapper, -4, "InvalidVersionId");
    const user_slice = std.mem.span(user);
    if (user_slice.len == 0) return emitInvalidArg(wrapper, -5, "InvalidUsername");

    var gen_uuid: ?[]u8 = null;
    defer if (gen_uuid) |u| std.heap.c_allocator.free(u);

    const uuid_slice: []const u8 = if (opts.uuid) |u_ptr| blk: {
        const s = std.mem.span(u_ptr);
        if (s.len > 0) break :blk s;
        gen_uuid = zigniter.mojang.offlineUuid(std.heap.c_allocator, user_slice) catch |err| return emitFailure(wrapper, err, -6);
        break :blk gen_uuid.?;
    } else blk: {
        gen_uuid = zigniter.mojang.offlineUuid(std.heap.c_allocator, user_slice) catch |err| return emitFailure(wrapper, err, -6);
        break :blk gen_uuid.?;
    };

    wrapper.engine.launch(.{
        .instance_dir = inst_slice,
        .version_id = ver_slice,
        .username = user_slice,
        .uuid = uuid_slice,
        .access_token = if (opts.access_token) |t| std.mem.span(t) else null,
        .custom_auth_url = if (opts.custom_auth_url) |u| std.mem.span(u) else null,
        .ram_mb = opts.ram_mb,
        .java_path = if (opts.java_path) |p| std.mem.span(p) else null,
    }) catch |err| {
        const code = if (err == error.InvalidUuid) -2 else mapErrorCode(err, -11);
        wrapper.engine.emit(.{
            .type = .err,
            .code = code,
            .text = @errorName(err),
        });
        return code;
    };
    return 0;
}

export fn zigniter_auth_microsoft(
    wrapper_opt: ?*EngineWrapper,
    client_id_c: ?[*:0]const u8,
    out_opt: ?*CAuthAccount,
) callconv(.c) i32 {
    const out = out_opt orelse return -2;
    zeroAuthAccount(out);
    const wrapper = wrapper_opt orelse return -1;

    var acc = wrapper.engine.loginMicrosoft(.{
        .client_id = if (client_id_c) |c| std.mem.span(c) else null,
    }) catch |err| {
        const code = mapErrorCode(err, -22);
        wrapper.engine.emit(.{ .type = .err, .code = code, .text = @errorName(err) });
        return code;
    };
    defer acc.deinit(wrapper.engine.allocator);

    populateCAuthAccount(out, acc) catch |err| return emitFailure(wrapper, err, -22);
    return 0;
}

export fn zigniter_auth_microsoft_refresh(
    wrapper_opt: ?*EngineWrapper,
    refresh_token_c: ?[*:0]const u8,
    client_id_c: ?[*:0]const u8,
    out_opt: ?*CAuthAccount,
) callconv(.c) i32 {
    const out = out_opt orelse return -2;
    zeroAuthAccount(out);
    const wrapper = wrapper_opt orelse return -1;
    const rt_c = refresh_token_c orelse return emitInvalidArg(wrapper, -2, "InvalidRefreshToken");
    const rt_slice = std.mem.span(rt_c);
    if (rt_slice.len == 0) return emitInvalidArg(wrapper, -2, "InvalidRefreshToken");

    var acc = wrapper.engine.refreshMicrosoft(
        rt_slice,
        if (client_id_c) |c| std.mem.span(c) else null,
    ) catch |err| {
        const code = mapErrorCode(err, -22);
        wrapper.engine.emit(.{ .type = .err, .code = code, .text = @errorName(err) });
        return code;
    };
    defer acc.deinit(wrapper.engine.allocator);

    populateCAuthAccount(out, acc) catch |err| return emitFailure(wrapper, err, -22);
    return 0;
}

export fn zigniter_auth_yggdrasil(
    wrapper_opt: ?*EngineWrapper,
    server_url_c: ?[*:0]const u8,
    username_c: ?[*:0]const u8,
    password_c: ?[*:0]const u8,
    out_opt: ?*CAuthAccount,
) callconv(.c) i32 {
    const out = out_opt orelse return -2;
    zeroAuthAccount(out);
    const wrapper = wrapper_opt orelse return -1;
    const url_c = server_url_c orelse return emitInvalidArg(wrapper, -2, "InvalidAuthUrl");
    const user_c = username_c orelse return emitInvalidArg(wrapper, -5, "InvalidUsername");
    const pass_c = password_c orelse return emitInvalidArg(wrapper, -2, "InvalidPassword");

    const url_slice = std.mem.span(url_c);
    const user_slice = std.mem.span(user_c);
    const pass_slice = std.mem.span(pass_c);
    if (url_slice.len == 0 or pass_slice.len == 0) return emitInvalidArg(wrapper, -2, "InvalidArg");
    if (user_slice.len == 0) return emitInvalidArg(wrapper, -5, "InvalidUsername");

    var acc = wrapper.engine.authenticateYggdrasil(
        url_slice,
        user_slice,
        pass_slice,
    ) catch |err| {
        const code = mapErrorCode(err, -22);
        wrapper.engine.emit(.{ .type = .err, .code = code, .text = @errorName(err) });
        return code;
    };
    defer acc.deinit(wrapper.engine.allocator);

    populateCAuthAccount(out, acc) catch |err| return emitFailure(wrapper, err, -22);
    return 0;
}

export fn zigniter_auth_yggdrasil_refresh(
    wrapper_opt: ?*EngineWrapper,
    server_url_c: ?[*:0]const u8,
    access_token_c: ?[*:0]const u8,
    client_token_c: ?[*:0]const u8,
    out_opt: ?*CAuthAccount,
) callconv(.c) i32 {
    const out = out_opt orelse return -2;
    zeroAuthAccount(out);
    const wrapper = wrapper_opt orelse return -1;
    const url_c = server_url_c orelse return emitInvalidArg(wrapper, -2, "InvalidAuthUrl");
    const at_c = access_token_c orelse return emitInvalidArg(wrapper, -2, "InvalidAccessToken");

    const url_slice = std.mem.span(url_c);
    const at_slice = std.mem.span(at_c);
    if (url_slice.len == 0 or at_slice.len == 0) return emitInvalidArg(wrapper, -2, "InvalidArg");

    var acc = wrapper.engine.refreshYggdrasil(
        url_slice,
        at_slice,
        if (client_token_c) |ct| std.mem.span(ct) else null,
    ) catch |err| {
        const code = mapErrorCode(err, -22);
        wrapper.engine.emit(.{ .type = .err, .code = code, .text = @errorName(err) });
        return code;
    };
    defer acc.deinit(wrapper.engine.allocator);

    populateCAuthAccount(out, acc) catch |err| return emitFailure(wrapper, err, -22);
    return 0;
}

export fn zigniter_free_auth_account(acc_opt: ?*CAuthAccount) callconv(.c) void {
    const acc = acc_opt orelse return;
    if (acc.username) |p| std.heap.c_allocator.free(std.mem.span(p));
    if (acc.uuid) |p| std.heap.c_allocator.free(std.mem.span(p));
    if (acc.access_token) |p| {
        const token = std.mem.span(p);
        std.crypto.secureZero(u8, token);
        std.heap.c_allocator.free(token);
    }
    if (acc.refresh_token) |p| {
        const token = std.mem.span(p);
        std.crypto.secureZero(u8, token);
        std.heap.c_allocator.free(token);
    }
    if (acc.custom_auth_url) |p| std.heap.c_allocator.free(std.mem.span(p));
    zeroAuthAccount(acc);
}

export fn zigniter_list_versions_json(wrapper_opt: ?*EngineWrapper) callconv(.c) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const raw = wrapper.engine.fetchManifestJson() catch |err| {
        _ = emitFailure(wrapper, err, -14);
        return null;
    };
    defer wrapper.engine.allocator.free(raw);

    const duped = std.heap.c_allocator.dupeSentinel(u8, raw, 0) catch return null;
    return duped.ptr;
}

fn emitInvalidArg(wrapper: *EngineWrapper, code: i32, msg: []const u8) i32 {
    wrapper.engine.emit(.{ .type = .err, .code = code, .text = msg });
    return code;
}

fn emitFailure(wrapper: *EngineWrapper, err: anyerror, fallback: i32) i32 {
    const code = mapErrorCode(err, fallback);
    wrapper.engine.emit(.{ .type = .err, .code = code, .text = @errorName(err) });
    return code;
}

fn jsonCString(value: anytype) ![*:0]u8 {
    const a = std.heap.c_allocator;
    const raw = try std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
    defer a.free(raw);
    return try dupeCString(raw);
}

export fn zigniter_install_modloader(
    wrapper_opt: ?*EngineWrapper,
    loader_c: ?[*:0]const u8,
    game_c: ?[*:0]const u8,
    version_c: ?[*:0]const u8,
    out_id: ?*?[*:0]u8,
) callconv(.c) i32 {
    if (out_id) |out| out.* = null;
    const wrapper = wrapper_opt orelse return -1;
    const loader_ptr = loader_c orelse return emitInvalidArg(wrapper, -2, "InvalidLoader");
    const loader = std.meta.stringToEnum(zigniter.modloaders.Kind, std.mem.span(loader_ptr)) orelse return emitInvalidArg(wrapper, -2, "InvalidLoader");
    const game_ptr = game_c orelse return emitInvalidArg(wrapper, -4, "InvalidVersionId");
    const game = std.mem.span(game_ptr);
    if (game.len == 0) return emitInvalidArg(wrapper, -4, "InvalidVersionId");
    const version = if (version_c) |ptr| std.mem.span(ptr) else "";
    const installed = wrapper.engine.installModloader(loader, game, if (version.len == 0) null else version) catch |err|
        return emitFailure(wrapper, err, -10);
    defer installed.deinit(wrapper.engine.allocator);
    if (out_id) |out| out.* = dupeCString(installed.id) catch |err| return emitFailure(wrapper, err, -10);
    return 0;
}

export fn zigniter_list_modloader_versions_json(
    wrapper_opt: ?*EngineWrapper,
    loader_c: ?[*:0]const u8,
    game_c: ?[*:0]const u8,
) callconv(.c) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const loader_ptr = loader_c orelse {
        _ = emitInvalidArg(wrapper, -2, "InvalidLoader");
        return null;
    };
    const loader = std.meta.stringToEnum(zigniter.modloaders.Kind, std.mem.span(loader_ptr)) orelse {
        _ = emitInvalidArg(wrapper, -2, "InvalidLoader");
        return null;
    };
    const game_ptr = game_c orelse {
        _ = emitInvalidArg(wrapper, -4, "InvalidVersionId");
        return null;
    };
    const game = std.mem.span(game_ptr);
    if (game.len == 0) {
        _ = emitInvalidArg(wrapper, -4, "InvalidVersionId");
        return null;
    }
    const versions = wrapper.engine.listModloaderVersions(loader, game) catch |err| {
        _ = emitFailure(wrapper, err, -10);
        return null;
    };
    defer versions.deinit();
    return jsonCString(versions.value) catch null;
}

export fn zigniter_save_instance_json(wrapper_opt: ?*EngineWrapper, config_c: ?[*:0]const u8) callconv(.c) i32 {
    const wrapper = wrapper_opt orelse return -1;
    const raw_ptr = config_c orelse return emitInvalidArg(wrapper, -2, "NullConfigJson");
    const raw = std.mem.span(raw_ptr);
    const config = std.json.parseFromSlice(zigniter.instance.Config, wrapper.engine.allocator, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| return emitFailure(wrapper, err, -2);
    defer config.deinit();
    wrapper.engine.saveInstance(config.value) catch |err| return emitFailure(wrapper, err, -29);
    return 0;
}

export fn zigniter_load_instance_json(wrapper_opt: ?*EngineWrapper, name_c: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const name_ptr = name_c orelse {
        _ = emitInvalidArg(wrapper, -2, "NullInstanceName");
        return null;
    };
    const name = std.mem.span(name_ptr);
    if (name.len == 0) {
        _ = emitInvalidArg(wrapper, -2, "InvalidInstanceName");
        return null;
    }
    const config = wrapper.engine.loadInstance(name) catch |err| {
        _ = emitFailure(wrapper, err, -29);
        return null;
    };
    defer config.deinit();
    return jsonCString(config.value) catch null;
}

export fn zigniter_list_instances_json(wrapper_opt: ?*EngineWrapper) callconv(.c) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const profiles = wrapper.engine.listInstances() catch |err| {
        _ = emitFailure(wrapper, err, -29);
        return null;
    };
    defer profiles.deinit();
    return jsonCString(profiles.items) catch null;
}

export fn zigniter_launch_instance(
    wrapper_opt: ?*EngineWrapper,
    name_c: ?[*:0]const u8,
    options_c: ?[*:0]const u8,
) callconv(.c) i32 {
    const wrapper = wrapper_opt orelse return -1;
    const name_ptr = name_c orelse return emitInvalidArg(wrapper, -2, "NullInstanceName");
    const name = std.mem.span(name_ptr);
    const options_slice = if (options_c) |ptr| std.mem.span(ptr) else "";
    const options = if (options_slice.len > 0)
        std.json.parseFromSlice(zigniter.instance.LaunchOverrides, wrapper.engine.allocator, options_slice, .{
            .ignore_unknown_fields = true,
        }) catch |err| return emitFailure(wrapper, err, -2)
    else
        null;
    defer if (options) |parsed| parsed.deinit();
    wrapper.engine.launchInstance(name, if (options) |parsed| parsed.value else .{}) catch |err| return emitFailure(wrapper, err, -11);
    return 0;
}

const CJsonLaunchOptions = struct {
    instance_dir: []const u8,
    version_id: []const u8,
    username: []const u8,
    uuid: ?[]const u8 = null,
    access_token: ?[]const u8 = null,
    custom_auth_url: ?[]const u8 = null,
    ram_mb: u32 = 4096,
    java_path: ?[]const u8 = null,
    jvm_args: []const []const u8 = &.{},
    game_args: []const []const u8 = &.{},
    window_width: ?u32 = null,
    window_height: ?u32 = null,
    offline: bool = false,
};

const version_z: [zigniter.version.len:0]u8 = blk: {
    var buf: [zigniter.version.len:0]u8 = @splat(0);
    @memcpy(buf[0..zigniter.version.len], zigniter.version);
    break :blk buf;
};

export fn zigniter_version() callconv(.c) [*:0]const u8 {
    return &version_z;
}

export fn zigniter_launch_json(wrapper_opt: ?*EngineWrapper, options_c: ?[*:0]const u8) callconv(.c) i32 {
    const wrapper = wrapper_opt orelse return -1;
    const raw_ptr = options_c orelse return emitInvalidArg(wrapper, -2, "NullOptionsJson");
    const raw = std.mem.span(raw_ptr);
    const parsed = std.json.parseFromSlice(CJsonLaunchOptions, wrapper.engine.allocator, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| return emitFailure(wrapper, err, -2);
    defer parsed.deinit();

    const v = parsed.value;
    if (v.instance_dir.len == 0) return emitInvalidArg(wrapper, -3, "InvalidInstanceDir");
    if (v.version_id.len == 0) return emitInvalidArg(wrapper, -4, "InvalidVersionId");
    if (v.username.len == 0) return emitInvalidArg(wrapper, -5, "InvalidUsername");
    if ((v.window_width == null) != (v.window_height == null) or
        v.window_width == 0 or v.window_height == 0) return emitInvalidArg(wrapper, -2, "InvalidWindowSize");

    var gen_uuid: ?[]u8 = null;
    defer if (gen_uuid) |u| wrapper.engine.allocator.free(u);

    const uuid_slice: []const u8 = if (v.uuid) |u| blk: {
        if (u.len > 0) break :blk u;
        gen_uuid = zigniter.mojang.offlineUuid(wrapper.engine.allocator, v.username) catch |err| return emitFailure(wrapper, err, -6);
        break :blk gen_uuid.?;
    } else blk: {
        gen_uuid = zigniter.mojang.offlineUuid(wrapper.engine.allocator, v.username) catch |err| return emitFailure(wrapper, err, -6);
        break :blk gen_uuid.?;
    };

    wrapper.engine.resetCancel();
    if (!v.offline) {
        wrapper.engine.prepareVersionLocked(v.version_id) catch |err| return emitFailure(wrapper, err, -10);
    }

    wrapper.engine.launchPrepared(.{
        .instance_dir = v.instance_dir,
        .version_id = v.version_id,
        .username = v.username,
        .uuid = uuid_slice,
        .access_token = v.access_token,
        .custom_auth_url = v.custom_auth_url,
        .ram_mb = v.ram_mb,
        .java_path = v.java_path,
        .jvm_args = v.jvm_args,
        .game_args = v.game_args,
        .window_width = v.window_width,
        .window_height = v.window_height,
        .offline = v.offline,
    }) catch |err| {
        if (err == error.InvalidUuid) return emitInvalidArg(wrapper, -2, "InvalidUuid");
        return emitFailure(wrapper, err, -11);
    };
    return 0;
}

fn buildAccountFromC(
    a: std.mem.Allocator,
    provider: zigniter.AuthProvider,
    user_slice: []const u8,
    uuid_slice: []const u8,
    tok_slice: []const u8,
    refresh_c: ?[*:0]const u8,
    auth_url_c: ?[*:0]const u8,
    client_id_c: ?[*:0]const u8,
    expires_at: i64,
) !zigniter.Account {
    const username = try a.dupe(u8, user_slice);
    errdefer a.free(username);
    const uuid = try zigniter.auth.formatDashedUuid(a, uuid_slice);
    errdefer a.free(uuid);
    const access_token = try a.dupe(u8, tok_slice);
    errdefer {
        std.crypto.secureZero(u8, access_token);
        a.free(access_token);
    }
    const refresh_token: ?[]u8 = if (refresh_c) |rt_c| blk: {
        const s = std.mem.span(rt_c);
        break :blk if (s.len > 0) try a.dupe(u8, s) else null;
    } else null;
    errdefer if (refresh_token) |rt| {
        std.crypto.secureZero(u8, rt);
        a.free(rt);
    };
    const custom_auth_url: ?[]u8 = if (auth_url_c) |u_c| blk: {
        const s = std.mem.span(u_c);
        break :blk if (s.len > 0) try a.dupe(u8, s) else null;
    } else null;
    errdefer if (custom_auth_url) |u| a.free(u);
    const client_id: ?[]u8 = if (client_id_c) |cid_c| blk: {
        const s = std.mem.span(cid_c);
        break :blk if (s.len > 0) try a.dupe(u8, s) else null;
    } else null;
    errdefer if (client_id) |cid| a.free(cid);

    return .{
        .provider = provider,
        .username = username,
        .uuid = uuid,
        .access_token = access_token,
        .refresh_token = refresh_token,
        .custom_auth_url = custom_auth_url,
        .client_id = client_id,
        .expires_at = expires_at,
    };
}

export fn zigniter_save_account(
    wrapper_opt: ?*EngineWrapper,
    account_name_c: ?[*:0]const u8,
    account_opt: ?*const CAuthAccount,
    client_id_c: ?[*:0]const u8,
) callconv(.c) i32 {
    const wrapper = wrapper_opt orelse return -1;
    const name_c = account_name_c orelse return emitInvalidArg(wrapper, -2, "InvalidAccountName");
    const name_slice = std.mem.span(name_c);
    if (name_slice.len == 0) return emitInvalidArg(wrapper, -2, "InvalidAccountName");
    const c_acc = account_opt orelse return emitInvalidArg(wrapper, -2, "NullAccount");

    const provider = std.enums.fromInt(zigniter.AuthProvider, c_acc.provider) orelse
        return emitInvalidArg(wrapper, -2, "InvalidAuthProvider");

    const user_c = c_acc.username orelse return emitInvalidArg(wrapper, -5, "InvalidUsername");
    const uuid_c = c_acc.uuid orelse return emitInvalidArg(wrapper, -2, "InvalidUuid");
    const tok_c = c_acc.access_token orelse return emitInvalidArg(wrapper, -2, "InvalidAccessToken");
    const user_slice = std.mem.span(user_c);
    const uuid_slice = std.mem.span(uuid_c);
    const tok_slice = std.mem.span(tok_c);
    if (user_slice.len == 0) return emitInvalidArg(wrapper, -5, "InvalidUsername");
    if (uuid_slice.len == 0 or tok_slice.len == 0) return emitInvalidArg(wrapper, -2, "InvalidArg");

    const a = wrapper.engine.allocator;
    var acc = buildAccountFromC(
        a,
        provider,
        user_slice,
        uuid_slice,
        tok_slice,
        c_acc.refresh_token,
        c_acc.custom_auth_url,
        client_id_c,
        c_acc.expires_at,
    ) catch |err| {
        if (err == error.InvalidUuid) return emitInvalidArg(wrapper, -2, "InvalidUuid");
        return emitFailure(wrapper, err, -22);
    };
    defer acc.deinit(a);

    wrapper.engine.saveAccount(name_slice, acc) catch |err| return emitFailure(wrapper, err, -22);
    return 0;
}

export fn zigniter_load_account(
    wrapper_opt: ?*EngineWrapper,
    account_name_c: ?[*:0]const u8,
    out_opt: ?*CAuthAccount,
) callconv(.c) i32 {
    const out = out_opt orelse return -2;
    zeroAuthAccount(out);
    const wrapper = wrapper_opt orelse return -1;
    const name_c = account_name_c orelse return emitInvalidArg(wrapper, -2, "InvalidAccountName");
    const name_slice = std.mem.span(name_c);
    if (name_slice.len == 0) return emitInvalidArg(wrapper, -2, "InvalidAccountName");

    var acc = wrapper.engine.loadAccount(name_slice) catch |err| return emitFailure(wrapper, err, -22);
    defer acc.deinit(wrapper.engine.allocator);

    populateCAuthAccount(out, acc) catch |err| return emitFailure(wrapper, err, -22);
    return 0;
}

export fn zigniter_refresh_account(
    wrapper_opt: ?*EngineWrapper,
    account_name_c: ?[*:0]const u8,
    out_opt: ?*CAuthAccount,
) callconv(.c) i32 {
    const out = out_opt orelse return -2;
    zeroAuthAccount(out);
    const wrapper = wrapper_opt orelse return -1;
    const name_c = account_name_c orelse return emitInvalidArg(wrapper, -2, "InvalidAccountName");
    const name_slice = std.mem.span(name_c);
    if (name_slice.len == 0) return emitInvalidArg(wrapper, -2, "InvalidAccountName");

    var acc = wrapper.engine.loadAccount(name_slice) catch |err| return emitFailure(wrapper, err, -22);
    defer acc.deinit(wrapper.engine.allocator);

    const updated = wrapper.engine.refreshAccount(&acc) catch |err| return emitFailure(wrapper, err, -22);
    if (updated) {
        wrapper.engine.saveAccount(name_slice, acc) catch |err| return emitFailure(wrapper, err, -22);
    }

    populateCAuthAccount(out, acc) catch |err| return emitFailure(wrapper, err, -22);
    return 0;
}

export fn zigniter_delete_account(wrapper_opt: ?*EngineWrapper, account_name_c: ?[*:0]const u8) callconv(.c) i32 {
    const wrapper = wrapper_opt orelse return -1;
    const name_c = account_name_c orelse return emitInvalidArg(wrapper, -2, "InvalidAccountName");
    const name_slice = std.mem.span(name_c);
    if (name_slice.len == 0) return emitInvalidArg(wrapper, -2, "InvalidAccountName");

    wrapper.engine.deleteAccount(name_slice) catch |err| return emitFailure(wrapper, err, -22);
    return 0;
}

export fn zigniter_list_accounts_json(wrapper_opt: ?*EngineWrapper) callconv(.c) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const names = wrapper.engine.listAccounts() catch |err| {
        _ = emitFailure(wrapper, err, -22);
        return null;
    };
    defer {
        for (names) |n| wrapper.engine.allocator.free(n);
        wrapper.engine.allocator.free(names);
    }
    return jsonCString(names) catch null;
}

export fn zigniter_delete_instance(wrapper_opt: ?*EngineWrapper, name_c: ?[*:0]const u8) callconv(.c) i32 {
    const wrapper = wrapper_opt orelse return -1;
    const name_ptr = name_c orelse return emitInvalidArg(wrapper, -2, "InvalidInstanceName");
    const name = std.mem.span(name_ptr);
    if (name.len == 0) return emitInvalidArg(wrapper, -2, "InvalidInstanceName");

    wrapper.engine.deleteInstance(name) catch |err| return emitFailure(wrapper, err, -29);
    return 0;
}

const CMrpackImportOptions = struct {
    mrpack_path: []const u8,
    instance_name: ?[]const u8 = null,
    include_optional: bool = true,
    ram_mb: ?u32 = null,
    account_name: ?[]const u8 = null,
    overwrite: bool = false,
};

export fn zigniter_import_mrpack_json(wrapper_opt: ?*EngineWrapper, options_c: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const raw_ptr = options_c orelse {
        _ = emitInvalidArg(wrapper, -2, "NullOptionsJson");
        return null;
    };
    const raw = std.mem.span(raw_ptr);
    const parsed = std.json.parseFromSlice(CMrpackImportOptions, wrapper.engine.allocator, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| {
        _ = emitFailure(wrapper, err, -2);
        return null;
    };
    defer parsed.deinit();

    const v = parsed.value;
    if (v.mrpack_path.len == 0) {
        _ = emitInvalidArg(wrapper, -2, "InvalidMrpackPath");
        return null;
    }

    const res = wrapper.engine.importMrpack(.{
        .mrpack_path = v.mrpack_path,
        .instance_name = v.instance_name,
        .include_optional = v.include_optional,
        .ram_mb = v.ram_mb,
        .account_name = v.account_name,
        .overwrite = v.overwrite,
    }) catch |err| {
        _ = emitFailure(wrapper, err, -31);
        return null;
    };
    defer res.deinit(wrapper.engine.allocator);

    return jsonCString(.{
        .instance_name = res.instance_name,
        .version_id = res.version_id,
        .minecraft_version = res.minecraft_version,
        .loader_kind = if (res.loader_kind) |k| @tagName(k) else null,
        .loader_version = res.loader_version,
        .files_downloaded = res.files_downloaded,
        .files_skipped = res.files_skipped,
        .overrides_copied = res.overrides_copied,
    }) catch null;
}

const CModrinthSearchOptions = struct {
    query: []const u8 = "",
    project_type: ?zigniter.modrinth.ProjectType = .mod,
    game_version: ?[]const u8 = null,
    loader: ?zigniter.modloaders.Kind = null,
    limit: u32 = 20,
    offset: u32 = 0,
    index: []const u8 = "relevance",
};

const CModrinthInstallOptions = struct {
    instance_name: []const u8,
    project: []const u8,
    version_id: ?[]const u8 = null,
    project_type: zigniter.modrinth.ProjectType = .mod,
    game_version: ?[]const u8 = null,
    loader: ?zigniter.modloaders.Kind = null,
    include_optional: bool = false,
};

fn curseForgeJson(
    comptime Options: type,
    comptime operation: anytype,
    wrapper_opt: ?*EngineWrapper,
    options: ?[*:0]const u8,
) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const raw = if (options) |ptr| std.mem.span(ptr) else "{}";
    const parsed = std.json.parseFromSlice(Options, wrapper.engine.allocator, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| {
        _ = emitFailure(wrapper, err, -2);
        return null;
    };
    defer parsed.deinit();
    const result = operation(wrapper.engine, parsed.value) catch |err| {
        _ = emitFailure(wrapper, err, -33);
        return null;
    };
    defer result.deinit();
    return jsonCString(result.response) catch null;
}

export fn zigniter_curseforge_search_json(wrapper: ?*EngineWrapper, options: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    return curseForgeJson(zigniter.curseforge.SearchOptions, zigniter.Engine.searchCurseForge, wrapper, options);
}

export fn zigniter_curseforge_import_json(wrapper: ?*EngineWrapper, options: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    return curseForgeJson(zigniter.curseforge.ImportOptions, zigniter.Engine.importCurseForge, wrapper, options);
}

export fn zigniter_modrinth_search_json(wrapper_opt: ?*EngineWrapper, options_c: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const raw = if (options_c) |ptr| std.mem.span(ptr) else "{}";
    const slice = if (raw.len == 0) "{}" else raw;
    const parsed = std.json.parseFromSlice(CModrinthSearchOptions, wrapper.engine.allocator, slice, .{
        .ignore_unknown_fields = true,
    }) catch |err| {
        _ = emitFailure(wrapper, err, -2);
        return null;
    };
    defer parsed.deinit();

    const v = parsed.value;
    const res = wrapper.engine.searchModrinth(.{
        .query = v.query,
        .project_type = v.project_type,
        .game_version = v.game_version,
        .loader = v.loader,
        .limit = v.limit,
        .offset = v.offset,
        .index = v.index,
    }) catch |err| {
        _ = emitFailure(wrapper, err, -32);
        return null;
    };
    defer res.deinit();
    return jsonCString(res.response) catch null;
}

export fn zigniter_modrinth_versions_json(
    wrapper_opt: ?*EngineWrapper,
    project_c: ?[*:0]const u8,
    game_version_c: ?[*:0]const u8,
    loader_c: ?[*:0]const u8,
) callconv(.c) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const proj_ptr = project_c orelse {
        _ = emitInvalidArg(wrapper, -2, "InvalidProject");
        return null;
    };
    const proj = std.mem.span(proj_ptr);
    if (proj.len == 0) {
        _ = emitInvalidArg(wrapper, -2, "InvalidProject");
        return null;
    }

    const gv: ?[]const u8 = if (game_version_c) |p| blk: {
        const s = std.mem.span(p);
        break :blk if (s.len > 0) s else null;
    } else null;

    const ldr: ?zigniter.modloaders.Kind = if (loader_c) |p| blk: {
        const s = std.mem.span(p);
        if (s.len == 0) break :blk null;
        break :blk std.meta.stringToEnum(zigniter.modloaders.Kind, s) orelse {
            _ = emitInvalidArg(wrapper, -2, "InvalidLoader");
            return null;
        };
    } else null;

    const vers = wrapper.engine.listModrinthVersions(proj, gv, ldr) catch |err| {
        _ = emitFailure(wrapper, err, -32);
        return null;
    };
    defer vers.deinit();
    return jsonCString(vers.items) catch null;
}

export fn zigniter_modrinth_install_json(wrapper_opt: ?*EngineWrapper, options_c: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const raw_ptr = options_c orelse {
        _ = emitInvalidArg(wrapper, -2, "NullOptionsJson");
        return null;
    };
    const raw = std.mem.span(raw_ptr);
    const parsed = std.json.parseFromSlice(CModrinthInstallOptions, wrapper.engine.allocator, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| {
        _ = emitFailure(wrapper, err, -2);
        return null;
    };
    defer parsed.deinit();

    const v = parsed.value;
    if (v.instance_name.len == 0 or v.project.len == 0) {
        _ = emitInvalidArg(wrapper, -2, "InvalidModrinthInstallArgs");
        return null;
    }

    const res = wrapper.engine.installModrinthProject(.{
        .instance_name = v.instance_name,
        .project = v.project,
        .version_id = v.version_id,
        .project_type = v.project_type,
        .game_version = v.game_version,
        .loader = v.loader,
        .include_optional = v.include_optional,
    }) catch |err| {
        _ = emitFailure(wrapper, err, -32);
        return null;
    };
    defer res.deinit();

    return jsonCString(.{
        .installed = res.installed,
        .downloaded = res.downloaded,
        .skipped = res.skipped,
    }) catch null;
}

export fn zigniter_list_instance_mods_json(wrapper_opt: ?*EngineWrapper, instance_c: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const name_ptr = instance_c orelse {
        _ = emitInvalidArg(wrapper, -2, "InvalidInstanceName");
        return null;
    };
    const name = std.mem.span(name_ptr);
    if (name.len == 0) {
        _ = emitInvalidArg(wrapper, -2, "InvalidInstanceName");
        return null;
    }

    const list = wrapper.engine.listInstanceMods(name) catch |err| {
        _ = emitFailure(wrapper, err, -29);
        return null;
    };
    defer list.deinit();
    return jsonCString(list.items) catch null;
}

export fn zigniter_remove_instance_mod(
    wrapper_opt: ?*EngineWrapper,
    instance_c: ?[*:0]const u8,
    target_c: ?[*:0]const u8,
) callconv(.c) i32 {
    const wrapper = wrapper_opt orelse return -1;
    const inst_ptr = instance_c orelse return emitInvalidArg(wrapper, -2, "InvalidInstanceName");
    const target_ptr = target_c orelse return emitInvalidArg(wrapper, -2, "InvalidModTarget");
    const inst = std.mem.span(inst_ptr);
    const target = std.mem.span(target_ptr);
    if (inst.len == 0 or target.len == 0) return emitInvalidArg(wrapper, -2, "InvalidArg");

    wrapper.engine.removeInstanceMod(inst, target) catch |err| return emitFailure(wrapper, err, -32);
    return 0;
}

export fn zigniter_diagnose_crash_json(
    log_text_c: ?[*:0]const u8,
    exit_code: i32,
    ram_mb: u32,
) callconv(.c) ?[*:0]u8 {
    const ptr = log_text_c orelse return null;
    const text = std.mem.span(ptr);
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const diag = zigniter.diagnostics.analyzeText(a, text, exit_code, null, ram_mb) catch return null;
    const json = zigniter.diagnostics.formatJson(a, diag) catch return null;
    return dupeCString(json) catch null;
}

export fn zigniter_find_system_java(wrapper_opt: ?*EngineWrapper, major_version: u32) callconv(.c) ?[*:0]u8 {
    const wrapper = wrapper_opt orelse return null;
    const path = wrapper.engine.findSystemJava(major_version) orelse return null;
    defer wrapper.engine.allocator.free(path);
    return dupeCString(path) catch null;
}

export fn zigniter_offline_uuid(username_c: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    const user_ptr = username_c orelse return null;
    const user = std.mem.span(user_ptr);
    if (user.len == 0) return null;
    const uuid = zigniter.mojang.offlineUuid(std.heap.c_allocator, user) catch return null;
    defer std.heap.c_allocator.free(uuid);
    return dupeCString(uuid) catch null;
}

export fn zigniter_free_string(str_opt: ?[*:0]u8) callconv(.c) void {
    const str = str_opt orelse return;
    std.heap.c_allocator.free(std.mem.span(str));
}

test "C-ABI create, cancel and destroy without leaks" {
    const cfg: CConfig = .{
        .root_dir = ".zig-cache/zigniter-capi-test",
        .max_concurrent_downloads = 4,
        .on_event = null,
        .userdata = null,
    };
    const eng = zigniter_create(&cfg) orelse return error.TestUnexpectedResult;
    zigniter_cancel(eng);
    zigniter_destroy(eng);
}

test "mapErrorCode maps core errors to documented C-ABI codes" {
    try std.testing.expectEqual(@as(i32, -5), mapErrorCode(error.InvalidUsername, -11));
    try std.testing.expectEqual(@as(i32, -13), mapErrorCode(error.Canceled, -10));
    try std.testing.expectEqual(@as(i32, -14), mapErrorCode(error.ManifestFetchFailed, -10));
    try std.testing.expectEqual(@as(i32, -15), mapErrorCode(error.VersionNotFound, -10));
    try std.testing.expectEqual(@as(i32, -16), mapErrorCode(error.VersionNotPrepared, -11));
    try std.testing.expectEqual(@as(i32, -17), mapErrorCode(error.JavaNotFound, -11));
    try std.testing.expectEqual(@as(i32, -18), mapErrorCode(error.Sha1Mismatch, -10));
    try std.testing.expectEqual(@as(i32, -21), mapErrorCode(error.UnsafePath, -10));
    try std.testing.expectEqual(@as(i32, -21), mapErrorCode(error.UnsafeAuthUrl, -22));
    try std.testing.expectEqual(@as(i32, -23), mapErrorCode(error.AuthDeclined, -22));
    try std.testing.expectEqual(@as(i32, -24), mapErrorCode(error.AuthExpired, -22));
    try std.testing.expectEqual(@as(i32, -25), mapErrorCode(error.MinecraftNotOwned, -22));
    try std.testing.expectEqual(@as(i32, -26), mapErrorCode(error.MinecraftProfileMissing, -22));
    try std.testing.expectEqual(@as(i32, -27), mapErrorCode(error.AuthlibInjectorFailed, -11));
}

test "zigniter_create, prepare, auth and launch validate empty strings and zero auth output on error" {
    const empty: [:0]const u8 = "";
    const bad_cfg: CConfig = .{ .root_dir = empty, .max_concurrent_downloads = 1, .on_event = null, .userdata = null };
    try std.testing.expect(zigniter_create(&bad_cfg) == null);

    const cfg: CConfig = .{ .root_dir = ".zig-cache/zigniter-capi-launch-test", .max_concurrent_downloads = 1, .on_event = null, .userdata = null };
    const eng = zigniter_create(&cfg) orelse return error.TestUnexpectedResult;
    defer zigniter_destroy(eng);

    try std.testing.expectEqual(@as(i32, -4), zigniter_prepare_version(eng, empty));

    var opts: CLaunchOptions = .{ .instance_dir = empty, .version_id = "1.20", .username = "Player", .uuid = null, .access_token = null, .custom_auth_url = null, .ram_mb = 1024, .java_path = null };
    try std.testing.expectEqual(@as(i32, -3), zigniter_launch(eng, &opts));
    opts.instance_dir = "instance";
    opts.version_id = empty;
    try std.testing.expectEqual(@as(i32, -4), zigniter_launch(eng, &opts));
    opts.version_id = "1.20";
    opts.username = empty;
    try std.testing.expectEqual(@as(i32, -5), zigniter_launch(eng, &opts));

    var out: CAuthAccount = std.mem.zeroes(CAuthAccount);
    out.access_token = @constCast("secret");
    try std.testing.expect(zigniter_auth_yggdrasil_refresh(null, "https://example.test", "token", null, &out) != 0);
    try std.testing.expect(out.access_token == null);

    try std.testing.expectEqual(@as(i32, -5), zigniter_auth_yggdrasil(eng, "https://ely.by", empty, "pass", &out));
    try std.testing.expectEqual(@as(i32, -2), zigniter_auth_yggdrasil(eng, "https://ely.by", "user", empty, &out));
    try std.testing.expectEqual(@as(i32, -2), zigniter_auth_microsoft_refresh(eng, empty, null, &out));
    try std.testing.expectEqual(@as(i32, -2), zigniter_auth_yggdrasil_refresh(eng, "https://ely.by", empty, null, &out));
}

test "C-ABI saves, reads and lists instance profiles with caller-owned strings" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);
    const cfg: CConfig = .{ .root_dir = root.ptr, .max_concurrent_downloads = 0, .on_event = null, .userdata = null };
    const engine = zigniter_create(&cfg) orelse return error.TestUnexpectedResult;
    defer std.testing.expectEqual(@as(usize, 0), destroyWrapper(engine)) catch @panic("C-ABI instance allocations leaked");
    const profile = "{\"name\":\"Test world\",\"version_id\":\"26.3\",\"ram_mb\":2048,\"extra_ui_meta\":true}";
    try std.testing.expectEqual(@as(i32, 0), zigniter_save_instance_json(engine, profile));
    const saved = zigniter_load_instance_json(engine, "Test world") orelse return error.TestUnexpectedResult;
    defer zigniter_free_string(saved);
    const parsed = try std.json.parseFromSlice(zigniter.instance.Config, a, std.mem.span(saved), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("26.3", parsed.value.version_id);
    try std.testing.expectEqual(@as(?u32, 2048), parsed.value.ram_mb);
    const list = zigniter_list_instances_json(engine) orelse return error.TestUnexpectedResult;
    defer zigniter_free_string(list);
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(list), "Test world") != null);
    try std.testing.expectEqual(@as(i32, -21), zigniter_launch_instance(engine, "../Test world", "{\"offline\":true}"));
    try std.testing.expectEqual(@as(i32, -21), zigniter_launch_instance(engine, "../Test world", ""));
}

test "C-ABI reuses a pinned Quilt profile, frees its ID and clears output on failure" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const runtime_dir = "runtimes/jre-legacy";
    const executable_path = runtime_dir ++ "/" ++ switch (builtin.os.tag) {
        .windows => "bin/java.exe",
        else => "bin/java",
    };
    const id = "quilt-loader-0.30.2-test-game";
    for ([_][]const u8{
        "versions/test-game",
        "versions/" ++ id,
        "assets/indexes",
        runtime_dir ++ "/bin",
    }) |dir| try tmp.dir.createDirPath(io, dir);
    const index = "{\"objects\":{}}";
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(index, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower);
    const parent_json = try std.fmt.allocPrint(a,
        \\{{"id":"test-game","mainClass":"Vanilla","assetIndex":{{"id":"fixture","sha1":"{s}","size":{d},"url":""}}}}
    , .{ &hash, index.len });
    defer a.free(parent_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/indexes/fixture.json", .data = index });
    try tmp.dir.writeFile(io, .{ .sub_path = "versions/test-game/test-game.json", .data = parent_json });
    try tmp.dir.writeFile(io, .{ .sub_path = "versions/test-game/test-game.jar", .data = "local artifact" });
    try tmp.dir.writeFile(io, .{ .sub_path = "versions/" ++ id ++ "/" ++ id ++ ".json", .data =
        \\{"id":"quilt-loader-0.30.2-test-game","inheritsFrom":"test-game","mainClass":"Quilt"}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = executable_path, .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = runtime_dir ++ "/.zigniter-stamp", .data = "major=8\nfixture" });

    const cfg: CConfig = .{ .root_dir = root.ptr, .max_concurrent_downloads = 1, .on_event = null, .userdata = null };
    const engine = zigniter_create(&cfg) orelse return error.TestUnexpectedResult;
    defer std.testing.expectEqual(@as(usize, 0), destroyWrapper(engine)) catch @panic("C-ABI loader allocations leaked");

    var output: ?[*:0]u8 = null;
    try std.testing.expectEqual(@as(i32, 0), zigniter_install_modloader(engine, "quilt", "test-game", "0.30.2", &output));
    const owned_id = output orelse return error.TestUnexpectedResult;
    defer zigniter_free_string(owned_id);
    try std.testing.expectEqualStrings(id, std.mem.span(owned_id));
    try std.testing.expectEqual(@as(i32, 0), zigniter_install_modloader(engine, "quilt", "test-game", "0.30.2", null));
    try std.testing.expect(zigniter_list_modloader_versions_json(engine, "quilt", "../test-game") == null);

    try std.testing.expectEqual(@as(i32, -1), zigniter_install_modloader(null, "quilt", "test-game", null, &output));
    try std.testing.expect(output == null);
    output = owned_id;
    try std.testing.expectEqual(@as(i32, -2), zigniter_install_modloader(engine, "unknown", "test-game", null, &output));
    try std.testing.expect(output == null);

    try tmp.dir.deleteFile(io, "versions/test-game/test-game.jar");
    output = owned_id;
    try std.testing.expectEqual(@as(i32, -10), zigniter_install_modloader(engine, "quilt", "test-game", "0.30.2", &output));
    try std.testing.expect(output == null);
    zigniter_free_string(null);
}

test "C-ABI accounts, delete instance, launch_json validation and helpers" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);

    try std.testing.expectEqualStrings(zigniter.version, std.mem.span(zigniter_version()));

    const uuid_ptr = zigniter_offline_uuid("Steve") orelse return error.TestUnexpectedResult;
    defer zigniter_free_string(uuid_ptr);
    try std.testing.expectEqual(@as(usize, 36), std.mem.span(uuid_ptr).len);
    try std.testing.expect(zigniter_offline_uuid("") == null);

    const cfg: CConfig = .{ .root_dir = root.ptr, .max_concurrent_downloads = 0, .on_event = null, .userdata = null };
    const engine = zigniter_create(&cfg) orelse return error.TestUnexpectedResult;
    defer std.testing.expectEqual(@as(usize, 0), destroyWrapper(engine)) catch @panic("C-ABI extended allocations leaked");

    var acc: CAuthAccount = .{
        .provider = @backingInt(zigniter.AuthProvider.yggdrasil),
        .username = @constCast("Tester"),
        .uuid = @constCast("11112222333344445555666677778888"),
        .access_token = @constCast("tok_abc"),
        .refresh_token = @constCast("cli_xyz"),
        .custom_auth_url = @constCast("https://ely.by"),
        .expires_at = 0,
    };
    try std.testing.expectEqual(@as(i32, 0), zigniter_save_account(engine, "main", &acc, null));

    var bad_provider = acc;
    bad_provider.provider = 99;
    try std.testing.expectEqual(@as(i32, -2), zigniter_save_account(engine, "bad_prov", &bad_provider, null));

    var bad_uuid = acc;
    bad_uuid.uuid = @constCast("not-a-uuid");
    try std.testing.expectEqual(@as(i32, -2), zigniter_save_account(engine, "bad_uuid", &bad_uuid, null));

    const acc_list = zigniter_list_accounts_json(engine) orelse return error.TestUnexpectedResult;
    defer zigniter_free_string(acc_list);
    try std.testing.expectEqualStrings("[\"main\"]", std.mem.span(acc_list));

    var loaded: CAuthAccount = std.mem.zeroes(CAuthAccount);
    try std.testing.expectEqual(@as(i32, 0), zigniter_load_account(engine, "main", &loaded));
    defer zigniter_free_auth_account(&loaded);
    try std.testing.expectEqualStrings("Tester", std.mem.span(loaded.username.?));
    try std.testing.expectEqualStrings("11112222-3333-4444-5555-666677778888", std.mem.span(loaded.uuid.?));

    try std.testing.expectEqual(@as(i32, 0), zigniter_delete_account(engine, "main"));
    try std.testing.expectEqual(@as(i32, -22), zigniter_load_account(engine, "main", &loaded));

    try std.testing.expectEqual(@as(i32, 0), zigniter_save_instance_json(engine, "{\"name\":\"Temp\",\"version_id\":\"26.3\"}"));
    try std.testing.expectEqual(@as(i32, 0), zigniter_delete_instance(engine, "Temp"));
    try std.testing.expectEqual(@as(i32, -29), zigniter_delete_instance(engine, "Temp"));

    try std.testing.expectEqual(@as(i32, -16), zigniter_launch_json(engine,
        \\{"instance_dir":"inst","version_id":"missing-ver","username":"Steve","offline":true}
    ));
    try std.testing.expectEqual(@as(i32, -2), zigniter_launch_json(engine,
        \\{"instance_dir":"inst","version_id":"26.3","username":"Steve","window_width":1280}
    ));

    if (zigniter_find_system_java(engine, 25)) |java_ptr| {
        zigniter_free_string(java_ptr);
    }

    try std.testing.expect(zigniter_import_mrpack_json(engine, "{\"mrpack_path\":\"\"}") == null);
    try std.testing.expect(zigniter_import_mrpack_json(engine, "{\"mrpack_path\":\"missing.mrpack\"}") == null);

    try std.testing.expect(zigniter_modrinth_versions_json(engine, "", null, null) == null);
    try std.testing.expect(zigniter_modrinth_versions_json(engine, "sodium", null, "unknown") == null);
    try std.testing.expect(zigniter_modrinth_install_json(engine, "{\"instance_name\":\"\",\"project\":\"sodium\"}") == null);

    try std.testing.expectEqual(@as(i32, 0), zigniter_save_instance_json(engine, "{\"name\":\"ModInst\",\"version_id\":\"1.21.1\"}"));
    const empty_mods = zigniter_list_instance_mods_json(engine, "ModInst") orelse return error.TestUnexpectedResult;
    defer zigniter_free_string(empty_mods);
    try std.testing.expectEqualStrings("[]", std.mem.span(empty_mods));
    try std.testing.expectEqual(@as(i32, -32), zigniter_remove_instance_mod(engine, "ModInst", "missing"));

    const crash_json = zigniter_diagnose_crash_json("java.lang.OutOfMemoryError: Java heap space", 1, 2048) orelse return error.TestUnexpectedResult;
    defer zigniter_free_string(crash_json);
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(crash_json), "out_of_memory") != null);
}
