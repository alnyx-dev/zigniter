const std = @import("std");
const engine_mod = @import("engine.zig");
const events = @import("events.zig");
const mojang = @import("mojang.zig");
const auth = @import("auth.zig");
const modloaders = @import("modloaders.zig");
const instance = @import("instance.zig");
const curseforge = @import("curseforge.zig");
const mrpack = @import("mrpack.zig");
const modrinth = @import("modrinth.zig");
const diagnostics = @import("diagnostics.zig");

const VERSION = @import("build_options").version;
const MAX_LINE_BYTES: usize = 4 * 1024 * 1024;

pub const WriteFn = *const fn (ctx: *anyopaque, line: []const u8) void;

pub const Server = struct {
    allocator: std.mem.Allocator,
    engine: *engine_mod.Engine,
    write_ctx: *anyopaque,
    write_fn: WriteFn,
    out_mutex: std.Io.Mutex = .init,
    busy: std.atomic.Value(bool) = .init(false),
    shutting_down: std.atomic.Value(bool) = .init(false),

    pub fn init(allocator: std.mem.Allocator, engine: *engine_mod.Engine, write_ctx: *anyopaque, write_fn: WriteFn) Server {
        return .{
            .allocator = allocator,
            .engine = engine,
            .write_ctx = write_ctx,
            .write_fn = write_fn,
        };
    }

    pub fn onEngineEvent(event: events.Event, userdata: ?*anyopaque) void {
        const self: *Server = @ptrCast(@alignCast(userdata orelse return));
        const type_name = switch (event.type) {
            .progress => "progress",
            .stage => "stage",
            .game_log => "game_log",
            .exit => "exit",
            .err => "error",
            .auth_code => "auth_code",
            .crash_report => "crash_report",
        };
        const line = std.json.Stringify.valueAlloc(self.allocator, .{
            .jsonrpc = "2.0",
            .method = "event",
            .params = .{
                .type = type_name,
                .current = event.current,
                .total = event.total,
                .code = event.code,
                .text = event.text,
            },
        }, .{}) catch return;
        defer self.allocator.free(line);
        self.writeLine(line);
    }

    fn writeLine(self: *Server, line: []const u8) void {
        const io = self.engine.io();
        self.out_mutex.lockUncancelable(io);
        defer self.out_mutex.unlock(io);
        self.write_fn(self.write_ctx, line);
    }

    fn sendResultRaw(self: *Server, id: std.json.Value, raw_result_json: []const u8) !void {
        const id_json = try std.json.Stringify.valueAlloc(self.allocator, id, .{});
        defer self.allocator.free(id_json);
        const line = try std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{
            id_json,
            raw_result_json,
        });
        defer self.allocator.free(line);
        self.writeLine(line);
    }

    fn sendResultValue(self: *Server, id: std.json.Value, value: anytype) !void {
        const raw = try std.json.Stringify.valueAlloc(self.allocator, value, .{
            .emit_null_optional_fields = false,
        });
        defer self.allocator.free(raw);
        try self.sendResultRaw(id, raw);
    }

    fn sendError(self: *Server, id: std.json.Value, code: i32, message: []const u8, err_name: ?[]const u8) void {
        const id_json = std.json.Stringify.valueAlloc(self.allocator, id, .{}) catch "null";
        defer if (id_json.ptr != @as([*]const u8, "null")) self.allocator.free(id_json);

        const body = if (err_name) |ename|
            std.json.Stringify.valueAlloc(self.allocator, .{
                .code = code,
                .message = message,
                .data = .{ .@"error" = ename },
            }, .{}) catch return
        else
            std.json.Stringify.valueAlloc(self.allocator, .{
                .code = code,
                .message = message,
            }, .{}) catch return;
        defer self.allocator.free(body);

        const line = std.fmt.allocPrint(self.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{s}}}", .{
            id_json,
            body,
        }) catch return;
        defer self.allocator.free(line);
        self.writeLine(line);
    }
};

fn mapRpcErrorCode(err: anyerror) i32 {
    return switch (err) {
        error.InvalidParams, error.InvalidUuid, error.InvalidMavenCoordinate => -32602,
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
        => -22,
        error.AuthDeclined => -23,
        error.AuthExpired => -24,
        error.MinecraftNotOwned => -25,
        error.MinecraftProfileMissing => -26,
        error.AuthlibInjectorFailed => -27,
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
        else => -32000,
    };
}

const RpcEnvelope = struct {
    jsonrpc: ?[]const u8 = null,
    id: ?std.json.Value = null,
    method: []const u8,
    params: ?std.json.Value = null,
};

fn isValidId(id: std.json.Value) bool {
    return switch (id) {
        .null, .integer, .string => true,
        else => false,
    };
}

fn parseParams(comptime T: type, a: std.mem.Allocator, params_opt: ?std.json.Value) !T {
    const val = params_opt orelse {
        return std.json.parseFromSliceLeaky(T, a, "{}", .{ .ignore_unknown_fields = true }) catch return error.InvalidParams;
    };
    if (val != .object and val != .null) return error.InvalidParams;
    const raw = try std.json.Stringify.valueAlloc(a, if (val == .null) std.json.Value{ .object = .{} } else val, .{});
    return std.json.parseFromSliceLeaky(T, a, raw, .{ .ignore_unknown_fields = true }) catch return error.InvalidParams;
}

fn accountView(acc: auth.Account) struct {
    provider: []const u8,
    username: []const u8,
    uuid: []const u8,
    access_token: []const u8,
    refresh_token: ?[]const u8,
    custom_auth_url: ?[]const u8,
    expires_at: i64,
} {
    return .{
        .provider = @tagName(acc.provider),
        .username = acc.username,
        .uuid = acc.uuid,
        .access_token = acc.access_token,
        .refresh_token = acc.refresh_token,
        .custom_auth_url = acc.custom_auth_url,
        .expires_at = acc.expires_at,
    };
}

fn dispatchMethod(
    server: *Server,
    a: std.mem.Allocator,
    method: []const u8,
    params_opt: ?std.json.Value,
    id: ?std.json.Value,
) !void {
    const eng = server.engine;

    if (std.mem.eql(u8, method, "offline_uuid")) {
        const P = struct { username: []const u8 };
        const p = try parseParams(P, a, params_opt);
        if (p.username.len == 0) return error.InvalidUsername;
        const uuid = try mojang.offlineUuid(a, p.username);
        if (id) |req_id| try server.sendResultValue(req_id, .{ .uuid = uuid });
    } else if (std.mem.eql(u8, method, "java.find")) {
        const P = struct { major: u32 = 25 };
        const p = try parseParams(P, a, params_opt);
        const found = eng.findSystemJava(p.major);
        defer if (found) |f| eng.allocator.free(f);
        if (id) |req_id| try server.sendResultValue(req_id, .{ .path = found });
    } else if (std.mem.eql(u8, method, "versions.list")) {
        const raw = try eng.fetchManifestJson();
        defer eng.allocator.free(raw);
        if (id) |req_id| try server.sendResultRaw(req_id, raw);
    } else if (std.mem.eql(u8, method, "prepare")) {
        const P = struct { version_id: []const u8 = "latest" };
        const p = try parseParams(P, a, params_opt);
        if (p.version_id.len == 0) return error.InvalidParams;
        try eng.prepareVersion(p.version_id);
        if (id) |req_id| try server.sendResultValue(req_id, .{ .ok = true });
    } else if (std.mem.eql(u8, method, "launch")) {
        const P = struct {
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
        const p = try parseParams(P, a, params_opt);
        if (p.instance_dir.len == 0 or p.version_id.len == 0 or p.username.len == 0) return error.InvalidParams;
        if ((p.window_width == null) != (p.window_height == null) or
            p.window_width == 0 or p.window_height == 0) return error.InvalidParams;
        const uuid = if (p.uuid) |u| (if (u.len > 0) u else try mojang.offlineUuid(a, p.username)) else try mojang.offlineUuid(a, p.username);
        if (!p.offline) try eng.prepareVersionLocked(p.version_id);
        try eng.launchPrepared(.{
            .instance_dir = p.instance_dir,
            .version_id = p.version_id,
            .username = p.username,
            .uuid = uuid,
            .access_token = p.access_token,
            .custom_auth_url = p.custom_auth_url,
            .ram_mb = p.ram_mb,
            .java_path = p.java_path,
            .jvm_args = p.jvm_args,
            .game_args = p.game_args,
            .window_width = p.window_width,
            .window_height = p.window_height,
            .offline = p.offline,
        });
        if (id) |req_id| try server.sendResultValue(req_id, .{ .ok = true });
    } else if (std.mem.eql(u8, method, "loaders.list")) {
        const P = struct { loader: modloaders.Kind, game_version: []const u8 };
        const p = try parseParams(P, a, params_opt);
        if (p.game_version.len == 0) return error.InvalidParams;
        const versions = try eng.listModloaderVersions(p.loader, p.game_version);
        defer versions.deinit();
        if (id) |req_id| try server.sendResultValue(req_id, versions.value);
    } else if (std.mem.eql(u8, method, "loaders.install")) {
        const P = struct { loader: modloaders.Kind, game_version: []const u8, loader_version: ?[]const u8 = null };
        const p = try parseParams(P, a, params_opt);
        if (p.game_version.len == 0) return error.InvalidParams;
        const lv = if (p.loader_version) |v| (if (v.len > 0) v else null) else null;
        const installed = try eng.installModloader(p.loader, p.game_version, lv);
        defer installed.deinit(eng.allocator);
        if (id) |req_id| try server.sendResultValue(req_id, .{
            .id = installed.id,
            .loader_version = installed.loader_version,
        });
    } else if (std.mem.eql(u8, method, "instance.save")) {
        const cfg = try parseParams(instance.Config, a, params_opt);
        try eng.saveInstance(cfg);
        if (id) |req_id| try server.sendResultValue(req_id, .{ .ok = true });
    } else if (std.mem.eql(u8, method, "instance.load")) {
        const P = struct { name: []const u8 };
        const p = try parseParams(P, a, params_opt);
        const cfg = try eng.loadInstance(p.name);
        defer cfg.deinit();
        if (id) |req_id| try server.sendResultValue(req_id, cfg.value);
    } else if (std.mem.eql(u8, method, "instance.list")) {
        const list = try eng.listInstances();
        defer list.deinit();
        if (id) |req_id| try server.sendResultValue(req_id, list.items);
    } else if (std.mem.eql(u8, method, "instance.delete")) {
        const P = struct { name: []const u8 };
        const p = try parseParams(P, a, params_opt);
        try eng.deleteInstance(p.name);
        if (id) |req_id| try server.sendResultValue(req_id, .{ .ok = true });
    } else if (std.mem.eql(u8, method, "instance.launch")) {
        const P = struct {
            name: []const u8,
            version_id: ?[]const u8 = null,
            username: ?[]const u8 = null,
            uuid: ?[]const u8 = null,
            access_token: ?[]const u8 = null,
            custom_auth_url: ?[]const u8 = null,
            ram_mb: ?u32 = null,
            java_path: ?[]const u8 = null,
            jvm_args: ?[]const []const u8 = null,
            game_args: ?[]const []const u8 = null,
            window_width: ?u32 = null,
            window_height: ?u32 = null,
            account_name: ?[]const u8 = null,
            offline: bool = false,
        };
        const p = try parseParams(P, a, params_opt);
        try eng.launchInstance(p.name, .{
            .version_id = p.version_id,
            .username = p.username,
            .uuid = p.uuid,
            .access_token = p.access_token,
            .custom_auth_url = p.custom_auth_url,
            .ram_mb = p.ram_mb,
            .java_path = p.java_path,
            .jvm_args = p.jvm_args,
            .game_args = p.game_args,
            .window_width = p.window_width,
            .window_height = p.window_height,
            .account_name = p.account_name,
            .offline = p.offline,
        });
        if (id) |req_id| try server.sendResultValue(req_id, .{ .ok = true });
    } else if (std.mem.eql(u8, method, "auth.ms")) {
        const P = struct { client_id: ?[]const u8 = null };
        const p = try parseParams(P, a, params_opt);
        var acc = try eng.loginMicrosoft(.{ .client_id = p.client_id });
        defer acc.deinit(eng.allocator);
        if (id) |req_id| try server.sendResultValue(req_id, accountView(acc));
    } else if (std.mem.eql(u8, method, "auth.ms_refresh")) {
        const P = struct { refresh_token: []const u8, client_id: ?[]const u8 = null };
        const p = try parseParams(P, a, params_opt);
        var acc = try eng.refreshMicrosoft(p.refresh_token, p.client_id);
        defer acc.deinit(eng.allocator);
        if (id) |req_id| try server.sendResultValue(req_id, accountView(acc));
    } else if (std.mem.eql(u8, method, "auth.yggdrasil")) {
        const P = struct { server_url: []const u8, username: []const u8, password: []const u8 };
        const p = try parseParams(P, a, params_opt);
        var acc = try eng.authenticateYggdrasil(p.server_url, p.username, p.password);
        defer acc.deinit(eng.allocator);
        if (id) |req_id| try server.sendResultValue(req_id, accountView(acc));
    } else if (std.mem.eql(u8, method, "auth.yggdrasil_refresh")) {
        const P = struct { server_url: []const u8, access_token: []const u8, client_token: ?[]const u8 = null };
        const p = try parseParams(P, a, params_opt);
        var acc = try eng.refreshYggdrasil(p.server_url, p.access_token, p.client_token);
        defer acc.deinit(eng.allocator);
        if (id) |req_id| try server.sendResultValue(req_id, accountView(acc));
    } else if (std.mem.eql(u8, method, "account.save")) {
        const P = struct {
            account_name: []const u8,
            provider: []const u8,
            username: []const u8,
            uuid: []const u8,
            access_token: []const u8,
            refresh_token: ?[]const u8 = null,
            custom_auth_url: ?[]const u8 = null,
            client_id: ?[]const u8 = null,
            expires_at: i64 = 0,
        };
        const p = try parseParams(P, a, params_opt);
        if (p.account_name.len == 0 or p.username.len == 0 or p.access_token.len == 0) return error.InvalidParams;
        const prov = std.meta.stringToEnum(auth.AuthProvider, p.provider) orelse return error.InvalidParams;
        var acc: auth.Account = .{
            .provider = prov,
            .username = try eng.allocator.dupe(u8, p.username),
            .uuid = try auth.formatDashedUuid(eng.allocator, p.uuid),
            .access_token = try eng.allocator.dupe(u8, p.access_token),
            .refresh_token = if (p.refresh_token) |rt| try eng.allocator.dupe(u8, rt) else null,
            .custom_auth_url = if (p.custom_auth_url) |u| try eng.allocator.dupe(u8, u) else null,
            .client_id = if (p.client_id) |c| try eng.allocator.dupe(u8, c) else null,
            .expires_at = p.expires_at,
        };
        defer acc.deinit(eng.allocator);
        try eng.saveAccount(p.account_name, acc);
        if (id) |req_id| try server.sendResultValue(req_id, .{ .ok = true });
    } else if (std.mem.eql(u8, method, "account.load")) {
        const P = struct { account_name: []const u8 };
        const p = try parseParams(P, a, params_opt);
        var acc = try eng.loadAccount(p.account_name);
        defer acc.deinit(eng.allocator);
        if (id) |req_id| try server.sendResultValue(req_id, accountView(acc));
    } else if (std.mem.eql(u8, method, "account.refresh")) {
        const P = struct { account_name: []const u8 };
        const p = try parseParams(P, a, params_opt);
        var acc = try eng.loadAccount(p.account_name);
        defer acc.deinit(eng.allocator);
        const updated = try eng.refreshAccount(&acc);
        if (updated) try eng.saveAccount(p.account_name, acc);
        if (id) |req_id| try server.sendResultValue(req_id, .{
            .updated = updated,
            .account = accountView(acc),
        });
    } else if (std.mem.eql(u8, method, "account.list")) {
        const names = try eng.listAccounts();
        defer {
            for (names) |n| eng.allocator.free(n);
            eng.allocator.free(names);
        }
        if (id) |req_id| try server.sendResultValue(req_id, names);
    } else if (std.mem.eql(u8, method, "account.delete")) {
        const P = struct { account_name: []const u8 };
        const p = try parseParams(P, a, params_opt);
        try eng.deleteAccount(p.account_name);
        if (id) |req_id| try server.sendResultValue(req_id, .{ .ok = true });
    } else if (std.mem.eql(u8, method, "curseforge.search")) {
        const opts = try parseParams(curseforge.SearchOptions, a, params_opt);
        const result = try eng.searchCurseForge(opts);
        defer result.deinit();
        if (id) |req_id| try server.sendResultValue(req_id, result.response);
    } else if (std.mem.eql(u8, method, "curseforge.import")) {
        const opts = try parseParams(curseforge.ImportOptions, a, params_opt);
        const result = try eng.importCurseForge(opts);
        defer result.deinit();
        if (id) |req_id| try server.sendResultValue(req_id, result.response);
    } else if (std.mem.eql(u8, method, "mrpack.import")) {
        const P = struct {
            mrpack_path: []const u8,
            instance_name: ?[]const u8 = null,
            include_optional: bool = true,
            ram_mb: ?u32 = null,
            account_name: ?[]const u8 = null,
            overwrite: bool = false,
        };
        const p = try parseParams(P, a, params_opt);
        const res = try eng.importMrpack(.{
            .mrpack_path = p.mrpack_path,
            .instance_name = p.instance_name,
            .include_optional = p.include_optional,
            .ram_mb = p.ram_mb,
            .account_name = p.account_name,
            .overwrite = p.overwrite,
        });
        defer res.deinit(eng.allocator);
        if (id) |req_id| try server.sendResultValue(req_id, .{
            .instance_name = res.instance_name,
            .version_id = res.version_id,
            .minecraft_version = res.minecraft_version,
            .loader_kind = if (res.loader_kind) |k| @tagName(k) else null,
            .loader_version = res.loader_version,
            .files_downloaded = res.files_downloaded,
            .files_skipped = res.files_skipped,
            .overrides_copied = res.overrides_copied,
        });
    } else if (std.mem.eql(u8, method, "modrinth.search")) {
        const P = struct {
            query: []const u8 = "",
            project_type: ?modrinth.ProjectType = .mod,
            game_version: ?[]const u8 = null,
            loader: ?modloaders.Kind = null,
            limit: u32 = 20,
            offset: u32 = 0,
            index: []const u8 = "relevance",
        };
        const p = try parseParams(P, a, params_opt);
        const res = try eng.searchModrinth(.{
            .query = p.query,
            .project_type = p.project_type,
            .game_version = p.game_version,
            .loader = p.loader,
            .limit = p.limit,
            .offset = p.offset,
            .index = p.index,
        });
        defer res.deinit();
        if (id) |req_id| try server.sendResultValue(req_id, res.response);
    } else if (std.mem.eql(u8, method, "modrinth.versions")) {
        const P = struct {
            project: []const u8,
            game_version: ?[]const u8 = null,
            loader: ?modloaders.Kind = null,
        };
        const p = try parseParams(P, a, params_opt);
        const vers = try eng.listModrinthVersions(p.project, p.game_version, p.loader);
        defer vers.deinit();
        if (id) |req_id| try server.sendResultValue(req_id, vers.items);
    } else if (std.mem.eql(u8, method, "modrinth.install")) {
        const P = struct {
            instance_name: []const u8,
            project: []const u8,
            version_id: ?[]const u8 = null,
            project_type: modrinth.ProjectType = .mod,
            game_version: ?[]const u8 = null,
            loader: ?modloaders.Kind = null,
            include_optional: bool = false,
        };
        const p = try parseParams(P, a, params_opt);
        const res = try eng.installModrinthProject(.{
            .instance_name = p.instance_name,
            .project = p.project,
            .version_id = p.version_id,
            .project_type = p.project_type,
            .game_version = p.game_version,
            .loader = p.loader,
            .include_optional = p.include_optional,
        });
        defer res.deinit();
        if (id) |req_id| try server.sendResultValue(req_id, .{
            .installed = res.installed,
            .downloaded = res.downloaded,
            .skipped = res.skipped,
        });
    } else if (std.mem.eql(u8, method, "modrinth.list")) {
        const P = struct { instance_name: []const u8 };
        const p = try parseParams(P, a, params_opt);
        const list = try eng.listInstanceMods(p.instance_name);
        defer list.deinit();
        if (id) |req_id| try server.sendResultValue(req_id, list.items);
    } else if (std.mem.eql(u8, method, "modrinth.remove")) {
        const P = struct { instance_name: []const u8, target: []const u8 };
        const p = try parseParams(P, a, params_opt);
        try eng.removeInstanceMod(p.instance_name, p.target);
        if (id) |req_id| try server.sendResultValue(req_id, .{ .ok = true });
    } else if (std.mem.eql(u8, method, "diagnostics.analyze")) {
        const P = struct { log_text: []const u8, exit_code: i32 = 1, ram_mb: u32 = 4096 };
        const p = try parseParams(P, a, params_opt);
        const diag = try diagnostics.analyzeText(a, p.log_text, p.exit_code, null, p.ram_mb);
        const raw = try diagnostics.formatJson(a, diag);
        if (id) |req_id| try server.sendResultRaw(req_id, raw);
    } else {
        return error.MethodNotFound;
    }
}

fn workerRun(server: *Server, owned_line: []u8) void {
    defer server.busy.store(false, .release);
    defer server.allocator.free(owned_line);

    var arena: std.heap.ArenaAllocator = .init(server.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = std.json.parseFromSliceLeaky(RpcEnvelope, a, owned_line, .{
        .ignore_unknown_fields = true,
    }) catch {
        server.sendError(.null, -32700, "Parse error", null);
        return;
    };

    if (parsed.id) |req_id| {
        if (!isValidId(req_id)) {
            server.sendError(.null, -32600, "Invalid Request", null);
            return;
        }
    }

    dispatchMethod(server, a, parsed.method, parsed.params, parsed.id) catch |err| {
        if (parsed.id) |req_id| {
            if (err == error.MethodNotFound) {
                server.sendError(req_id, -32601, "Method not found", null);
            } else {
                const code = mapRpcErrorCode(err);
                const msg = if (code == -32602) "Invalid params" else @errorName(err);
                server.sendError(req_id, code, msg, @errorName(err));
            }
        }
    };
}

/// Processes a single JSON-RPC request line synchronously (useful for tests or single-shot callers).
pub fn handleLineSync(server: *Server, raw_line: []const u8) void {
    const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
    if (trimmed.len == 0) return;

    var arena: std.heap.ArenaAllocator = .init(server.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const env = std.json.parseFromSliceLeaky(RpcEnvelope, a, trimmed, .{
        .ignore_unknown_fields = true,
    }) catch {
        server.sendError(.null, -32700, "Parse error", null);
        return;
    };

    if (env.jsonrpc) |v| {
        if (!std.mem.eql(u8, v, "2.0")) {
            server.sendError(env.id orelse .null, -32600, "Invalid Request", null);
            return;
        }
    }
    if (env.id) |req_id| {
        if (!isValidId(req_id)) {
            server.sendError(.null, -32600, "Invalid Request", null);
            return;
        }
    }

    if (std.mem.eql(u8, env.method, "ping")) {
        if (env.id) |req_id| server.sendResultValue(req_id, .{ .pong = true, .version = VERSION }) catch {};
        return;
    }
    if (std.mem.eql(u8, env.method, "version")) {
        if (env.id) |req_id| server.sendResultValue(req_id, VERSION) catch {};
        return;
    }
    if (std.mem.eql(u8, env.method, "cancel")) {
        server.engine.cancel();
        if (env.id) |req_id| server.sendResultValue(req_id, .{ .canceled = true }) catch {};
        return;
    }
    if (std.mem.eql(u8, env.method, "shutdown")) {
        server.shutting_down.store(true, .release);
        server.engine.cancel();
        if (env.id) |req_id| server.sendResultValue(req_id, .{ .ok = true }) catch {};
        return;
    }

    dispatchMethod(server, a, env.method, env.params, env.id) catch |err| {
        if (env.id) |req_id| {
            if (err == error.MethodNotFound) {
                server.sendError(req_id, -32601, "Method not found", null);
            } else {
                const code = mapRpcErrorCode(err);
                const msg = if (code == -32602) "Invalid params" else @errorName(err);
                server.sendError(req_id, code, msg, @errorName(err));
            }
        }
    };
}

fn processStreamLine(server: *Server, group: *std.Io.Group, raw_line: []const u8) void {
    const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
    if (trimmed.len == 0) return;

    var stack_arena: std.heap.ArenaAllocator = .init(server.allocator);
    defer stack_arena.deinit();
    const a = stack_arena.allocator();

    const env = std.json.parseFromSliceLeaky(RpcEnvelope, a, trimmed, .{
        .ignore_unknown_fields = true,
    }) catch {
        server.sendError(.null, -32700, "Parse error", null);
        return;
    };

    if (env.jsonrpc) |v| {
        if (!std.mem.eql(u8, v, "2.0")) {
            server.sendError(env.id orelse .null, -32600, "Invalid Request", null);
            return;
        }
    }
    if (env.id) |req_id| {
        if (!isValidId(req_id)) {
            server.sendError(.null, -32600, "Invalid Request", null);
            return;
        }
    }

    if (std.mem.eql(u8, env.method, "ping")) {
        if (env.id) |req_id| server.sendResultValue(req_id, .{ .pong = true, .version = VERSION }) catch {};
        return;
    }
    if (std.mem.eql(u8, env.method, "version")) {
        if (env.id) |req_id| server.sendResultValue(req_id, VERSION) catch {};
        return;
    }
    if (std.mem.eql(u8, env.method, "cancel")) {
        server.engine.cancel();
        if (env.id) |req_id| server.sendResultValue(req_id, .{ .canceled = true }) catch {};
        return;
    }
    if (std.mem.eql(u8, env.method, "shutdown")) {
        server.shutting_down.store(true, .release);
        server.engine.cancel();
        if (env.id) |req_id| server.sendResultValue(req_id, .{ .ok = true }) catch {};
        return;
    }
    if (std.mem.eql(u8, env.method, "offline_uuid") or
        std.mem.eql(u8, env.method, "java.find") or
        std.mem.eql(u8, env.method, "diagnostics.analyze"))
    {
        dispatchMethod(server, a, env.method, env.params, env.id) catch |err| {
            if (env.id) |req_id| {
                const code = mapRpcErrorCode(err);
                const msg = if (code == -32602) "Invalid params" else @errorName(err);
                server.sendError(req_id, code, msg, @errorName(err));
            }
        };
        return;
    }

    if (server.busy.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
        if (env.id) |req_id| {
            server.sendError(req_id, -32001, "Engine busy: another operation is in progress", "EngineBusy");
        }
        return;
    }

    server.engine.resetCancel();
    const owned_line = server.allocator.dupe(u8, trimmed) catch {
        server.busy.store(false, .release);
        if (env.id) |req_id| server.sendError(req_id, -32000, "Out of memory", "OutOfMemory");
        return;
    };
    group.async(server.engine.io(), workerRun, .{ server, owned_line });
}

pub fn serveStream(server: *Server, in_file: std.Io.File) !void {
    const io = server.engine.io();
    const prev_cb = server.engine.on_event;
    const prev_ud = server.engine.userdata;
    server.engine.on_event = Server.onEngineEvent;
    server.engine.userdata = server;
    defer {
        server.engine.on_event = prev_cb;
        server.engine.userdata = prev_ud;
    }

    var group: std.Io.Group = .init;
    defer group.await(io) catch {};

    var read_buf: [4096]u8 = undefined;
    var fr = in_file.reader(io, &read_buf);
    const reader = &fr.interface;

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(server.allocator);

    var overflowed = false;
    while (!server.shutting_down.load(.acquire)) {
        var chunk: [4096]u8 = undefined;
        const n = reader.readSliceShort(&chunk) catch break;
        if (n == 0) break;

        for (chunk[0..n]) |byte| {
            if (byte == '\n') {
                if (overflowed) {
                    server.sendError(.null, -32600, "Request too large", null);
                    overflowed = false;
                } else {
                    processStreamLine(server, &group, line_buf.items);
                }
                line_buf.clearRetainingCapacity();
            } else if (!overflowed) {
                if (line_buf.items.len >= MAX_LINE_BYTES) {
                    overflowed = true;
                    line_buf.clearRetainingCapacity();
                } else {
                    try line_buf.append(server.allocator, byte);
                }
            }
        }
    }

    if (!server.shutting_down.load(.acquire) and !overflowed and line_buf.items.len > 0) {
        processStreamLine(server, &group, line_buf.items);
    }
}

const StdoutSink = struct {
    io: std.Io,
    file: std.Io.File,

    fn write(raw_ctx: *anyopaque, line: []const u8) void {
        const self: *StdoutSink = @ptrCast(@alignCast(raw_ctx));
        self.file.writeStreamingAll(self.io, line) catch return;
        self.file.writeStreamingAll(self.io, "\n") catch return;
    }
};

pub fn serveStdio(eng: *engine_mod.Engine) !void {
    var sink: StdoutSink = .{
        .io = eng.io(),
        .file = std.Io.File.stdout(),
    };
    var server = Server.init(eng.allocator, eng, &sink, StdoutSink.write);
    try serveStream(&server, std.Io.File.stdin());
}

test "JSON-RPC server handles control, instances, diagnostics, events and protocol errors without leaks" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const eng = try engine_mod.Engine.init(a, .{ .root_dir = root });
    defer eng.deinit();

    const MemSink = struct {
        a: std.mem.Allocator,
        lines: std.ArrayList([]u8) = .empty,

        fn write(raw_ctx: *anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            const copy = self.a.dupe(u8, line) catch return;
            self.lines.append(self.a, copy) catch self.a.free(copy);
        }

        fn deinit(self: *@This()) void {
            for (self.lines.items) |l| self.a.free(l);
            self.lines.deinit(self.a);
        }
    };

    var sink: MemSink = .{ .a = a };
    defer sink.deinit();

    var server = Server.init(a, eng, &sink, MemSink.write);
    eng.on_event = Server.onEngineEvent;
    eng.userdata = &server;
    defer {
        eng.on_event = null;
        eng.userdata = null;
    }

    handleLineSync(&server, "{bad json");
    handleLineSync(&server, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}");
    handleLineSync(&server, "{\"jsonrpc\":\"2.0\",\"id\":\"u1\",\"method\":\"offline_uuid\",\"params\":{\"username\":\"Steve\"}}");
    handleLineSync(&server, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"unknown.fn\"}");
    handleLineSync(&server, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"instance.save\",\"params\":{\"name\":\"RpcTest\",\"version_id\":\"1.21.1\",\"ram_mb\":4096}}");
    handleLineSync(&server, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"instance.list\"}");
    handleLineSync(&server, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"diagnostics.analyze\",\"params\":{\"log_text\":\"java.lang.OutOfMemoryError: Java heap space\",\"exit_code\":1,\"ram_mb\":2048}}");
    eng.emitStage("hello stage");
    handleLineSync(&server, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"shutdown\"}");

    try std.testing.expectEqual(@as(usize, 9), sink.lines.items.len);
    try std.testing.expect(std.mem.indexOf(u8, sink.lines.items[0], "-32700") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.lines.items[1], "\"pong\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.lines.items[2], "\"id\":\"u1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.lines.items[3], "-32601") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.lines.items[4], "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.lines.items[5], "RpcTest") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.lines.items[6], "out_of_memory") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.lines.items[7], "\"method\":\"event\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, sink.lines.items[8], "\"ok\":true") != null);
    try std.testing.expect(server.shutting_down.load(.acquire));
    try std.testing.expect(eng.isCancelled());
}
