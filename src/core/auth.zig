const std = @import("std");
const builtin = @import("builtin");
const http = @import("http.zig");
const mojang = @import("mojang.zig");
const java = @import("java.zig");
const engine_mod = @import("engine.zig");

pub const DEFAULT_MS_CLIENT_ID = "00000000441cc96b";
pub const LIVE_DEVICE_URL = "https://login.live.com/oauth20_connect.srf";
pub const LIVE_TOKEN_URL = "https://login.live.com/oauth20_token.srf";
pub const LIVE_SCOPE = "service::user.auth.xboxlive.com::MBI_SSL";

pub const ENTRA_DEVICE_URL = "https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode";
pub const ENTRA_TOKEN_URL = "https://login.microsoftonline.com/consumers/oauth2/v2.0/token";
pub const ENTRA_SCOPE = "XboxLive.signin offline_access";

pub const XBL_AUTH_URL = "https://user.auth.xboxlive.com/user/authenticate";
pub const XSTS_AUTH_URL = "https://xsts.auth.xboxlive.com/xsts/authorize";
pub const MC_XBOX_LOGIN_URL = "https://api.minecraftservices.com/authentication/login_with_xbox";
pub const MC_ENTITLEMENTS_URL = "https://api.minecraftservices.com/entitlements/mcstore";
pub const MC_PROFILE_URL = "https://api.minecraftservices.com/minecraft/profile";

pub const AUTHLIB_LATEST_URL = "https://authlib-injector.yushi.moe/artifact/latest.json";

pub const Error = error{
    AuthFailed,
    AuthDeclined,
    AuthExpired,
    XboxAccountMissing,
    XboxLiveUnavailable,
    XboxAdultVerificationRequired,
    XboxChildAccountRestricted,
    InvalidAppRegistration,
    MinecraftNotOwned,
    MinecraftProfileMissing,
    AuthlibInjectorFailed,
    InvalidAuthResponse,
    NoProfileSelected,
    UnsafeAuthUrl,
    InvalidUuid,
};

pub const AuthProvider = enum(c_int) {
    offline = 0,
    microsoft = 1,
    yggdrasil = 2,
};

pub const MicrosoftEndpointMode = enum {
    auto,
    live_com,
    entra_v2,
};

pub const DeviceCodeInfo = struct {
    user_code: []const u8,
    device_code: []const u8,
    verification_uri: []const u8,
    message: []const u8,
    expires_in: u64,
    interval: u64,
};

pub const DeviceCodeCallback = *const fn (info: DeviceCodeInfo, userdata: ?*anyopaque) void;

pub const MicrosoftAuthOptions = struct {
    client_id: ?[]const u8 = null,
    endpoint_mode: MicrosoftEndpointMode = .auto,
    on_device_code: ?DeviceCodeCallback = null,
    userdata: ?*anyopaque = null,
    check_entitlements: bool = true,
};

pub const Account = struct {
    provider: AuthProvider,
    username: []u8,
    uuid: []u8,
    access_token: []u8,
    refresh_token: ?[]u8 = null,
    custom_auth_url: ?[]u8 = null,
    client_id: ?[]u8 = null,
    expires_at: i64 = 0,

    pub fn deinit(self: *Account, allocator: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.access_token);
        allocator.free(self.access_token);
        if (self.refresh_token) |rt| {
            std.crypto.secureZero(u8, rt);
            allocator.free(rt);
        }
        allocator.free(self.username);
        allocator.free(self.uuid);
        if (self.custom_auth_url) |u| allocator.free(u);
        if (self.client_id) |cid| allocator.free(cid);
        self.* = undefined;
    }

    pub fn isExpired(self: Account, io: std.Io, margin_seconds: i64) bool {
        if (self.expires_at <= 0) return false;
        const now = std.Io.Timestamp.now(io, .real).toSeconds();
        return now + margin_seconds >= self.expires_at;
    }
};

const OAuthTokens = struct {
    access_token: []const u8,
    refresh_token: ?[]const u8,
    expires_in: u64,
};

const TokenPollStep = union(enum) {
    pending: void,
    slow_down: void,
    ready: OAuthTokens,
};

const XboxToken = struct {
    token: []const u8,
    uhs: []const u8,
};

const MinecraftLogin = struct {
    access_token: []const u8,
    expires_in: u64,
};

const MinecraftProfile = struct {
    id: []const u8,
    name: []const u8,
};

const AuthlibArtifactInfo = struct {
    build_number: u64,
    version: []const u8,
    download_url: []const u8,
    sha256: []const u8,
};

pub fn isGuidClientId(id: []const u8) bool {
    if (id.len != 36) return false;
    for (id, 0..) |c, idx| {
        if (idx == 8 or idx == 13 or idx == 18 or idx == 23) {
            if (c != '-') return false;
        } else if (!std.ascii.isHex(c)) {
            return false;
        }
    }
    return true;
}

pub fn resolveEndpointMode(client_id: []const u8, requested: MicrosoftEndpointMode) MicrosoftEndpointMode {
    if (requested != .auto) return requested;
    return if (isGuidClientId(client_id)) .entra_v2 else .live_com;
}

pub fn formatDashedUuid(allocator: std.mem.Allocator, raw_uuid: []const u8) ![]u8 {
    var hex: [32]u8 = undefined;
    var n: usize = 0;
    for (raw_uuid) |c| {
        if (c == '-') continue;
        if (!std.ascii.isHex(c) or n >= 32) return Error.InvalidUuid;
        hex[n] = std.ascii.toLower(c);
        n += 1;
    }
    if (n != 32) return Error.InvalidUuid;

    return try std.fmt.allocPrint(allocator, "{s}-{s}-{s}-{s}-{s}", .{
        hex[0..8],
        hex[8..12],
        hex[12..16],
        hex[16..20],
        hex[20..32],
    });
}

fn appendFormUrlEncoded(list: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    const hex_chars = "0123456789ABCDEF";
    for (s) |c| {
        const is_unreserved = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
        if (is_unreserved) {
            try list.append(allocator, c);
        } else {
            try list.append(allocator, '%');
            try list.append(allocator, hex_chars[(c >> 4) & 0x0f]);
            try list.append(allocator, hex_chars[c & 0x0f]);
        }
    }
}

pub fn buildFormBody(allocator: std.mem.Allocator, pairs: []const [2][]const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);

    for (pairs, 0..) |pair, i| {
        if (i > 0) try list.append(allocator, '&');
        try appendFormUrlEncoded(&list, allocator, pair[0]);
        try list.append(allocator, '=');
        try appendFormUrlEncoded(&list, allocator, pair[1]);
    }
    return try list.toOwnedSlice(allocator);
}

/// Arena-allocated; caller owns returned slices via `a`.
pub fn parseDeviceCodeResponse(a: std.mem.Allocator, raw_json: []const u8) !DeviceCodeInfo {
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, raw_json, .{}) catch {
        return Error.InvalidAuthResponse;
    };
    if (val != .object) return Error.InvalidAuthResponse;
    const obj = val.object;

    if (obj.get("error")) |ev| {
        if (ev != .null) return Error.AuthFailed;
    }

    const dev_v = obj.get("device_code") orelse return Error.InvalidAuthResponse;
    const user_v = obj.get("user_code") orelse return Error.InvalidAuthResponse;
    const uri_v = obj.get("verification_uri") orelse obj.get("verification_url") orelse return Error.InvalidAuthResponse;
    if (dev_v != .string or user_v != .string or uri_v != .string) return Error.InvalidAuthResponse;

    const raw_expires: u64 = if (obj.get("expires_in")) |ev|
        (if (ev == .integer and ev.integer > 0) @intCast(ev.integer) else 900)
    else
        900;
    const expires_in: u64 = std.math.clamp(raw_expires, 1, 86400);

    const raw_interval: u64 = if (obj.get("interval")) |iv|
        (if (iv == .integer and iv.integer > 0) @intCast(iv.integer) else 5)
    else
        5;
    const interval: u64 = std.math.clamp(raw_interval, 1, 60);

    const message: []const u8 = if (obj.get("message")) |mv|
        (if (mv == .string) mv.string else "")
    else
        "";

    return .{
        .user_code = user_v.string,
        .device_code = dev_v.string,
        .verification_uri = uri_v.string,
        .message = message,
        .expires_in = expires_in,
        .interval = interval,
    };
}

/// Arena-allocated; caller owns returned slices via `a`.
pub fn parseTokenPollStep(a: std.mem.Allocator, status: std.http.Status, raw_json: []const u8) !TokenPollStep {
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, raw_json, .{}) catch {
        return if (status == .ok) Error.InvalidAuthResponse else Error.AuthFailed;
    };
    if (val != .object) return Error.InvalidAuthResponse;
    const obj = val.object;

    if (obj.get("error")) |err_v| {
        if (err_v == .string) {
            if (std.mem.eql(u8, err_v.string, "authorization_pending")) return .pending;
            if (std.mem.eql(u8, err_v.string, "slow_down")) return .slow_down;
            if (std.mem.eql(u8, err_v.string, "authorization_declined") or
                std.mem.eql(u8, err_v.string, "access_denied")) return Error.AuthDeclined;
            if (std.mem.eql(u8, err_v.string, "expired_token")) return Error.AuthExpired;
            return Error.AuthFailed;
        }
    }

    if (status != .ok) return Error.AuthFailed;

    const at_v = obj.get("access_token") orelse return Error.InvalidAuthResponse;
    if (at_v != .string or at_v.string.len == 0) return Error.InvalidAuthResponse;

    const rt: ?[]const u8 = if (obj.get("refresh_token")) |rv|
        (if (rv == .string and rv.string.len > 0) rv.string else null)
    else
        null;

    const raw_exp: u64 = if (obj.get("expires_in")) |ev|
        (if (ev == .integer and ev.integer > 0) @intCast(ev.integer) else 3600)
    else
        3600;
    const exp: u64 = @min(raw_exp, 365 * 24 * 3600);

    return .{ .ready = .{
        .access_token = at_v.string,
        .refresh_token = rt,
        .expires_in = exp,
    } };
}

pub fn mapXstsErrorCode(xerr: i64) Error {
    return switch (xerr) {
        2148916233 => Error.XboxAccountMissing,
        2148916235 => Error.XboxLiveUnavailable,
        2148916236, 2148916237 => Error.XboxAdultVerificationRequired,
        2148916238 => Error.XboxChildAccountRestricted,
        else => Error.AuthFailed,
    };
}

/// Arena-allocated; caller owns returned slices via `a`.
pub fn parseXboxAuthResponse(a: std.mem.Allocator, status: std.http.Status, raw_json: []const u8) !XboxToken {
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, raw_json, .{}) catch {
        return Error.InvalidAuthResponse;
    };
    if (val != .object) return Error.InvalidAuthResponse;
    const obj = val.object;

    if (status != .ok) {
        if (obj.get("XErr")) |xv| {
            if (xv == .integer) return mapXstsErrorCode(xv.integer);
        }
        return Error.AuthFailed;
    }

    const tok_v = obj.get("Token") orelse return Error.InvalidAuthResponse;
    if (tok_v != .string or tok_v.string.len == 0) return Error.InvalidAuthResponse;

    const claims_v = obj.get("DisplayClaims") orelse return Error.InvalidAuthResponse;
    if (claims_v != .object) return Error.InvalidAuthResponse;
    const xui_v = claims_v.object.get("xui") orelse return Error.InvalidAuthResponse;
    if (xui_v != .array or xui_v.array.items.len == 0) return Error.InvalidAuthResponse;
    const first_xui = xui_v.array.items[0];
    if (first_xui != .object) return Error.InvalidAuthResponse;
    const uhs_v = first_xui.object.get("uhs") orelse return Error.InvalidAuthResponse;
    if (uhs_v != .string or uhs_v.string.len == 0) return Error.InvalidAuthResponse;

    return .{
        .token = tok_v.string,
        .uhs = uhs_v.string,
    };
}

/// Arena-allocated; caller owns returned slices via `a`.
pub fn parseMinecraftLoginResponse(a: std.mem.Allocator, status: std.http.Status, raw_json: []const u8) !MinecraftLogin {
    if (status == .forbidden) return Error.InvalidAppRegistration;
    if (status != .ok) return Error.AuthFailed;

    const val = std.json.parseFromSliceLeaky(std.json.Value, a, raw_json, .{}) catch {
        return Error.InvalidAuthResponse;
    };
    if (val != .object) return Error.InvalidAuthResponse;
    const obj = val.object;

    const at_v = obj.get("access_token") orelse return Error.InvalidAuthResponse;
    if (at_v != .string or at_v.string.len == 0) return Error.InvalidAuthResponse;

    const raw_exp: u64 = if (obj.get("expires_in")) |ev|
        (if (ev == .integer and ev.integer > 0) @intCast(ev.integer) else 86400)
    else
        86400;
    const exp: u64 = @min(raw_exp, 365 * 24 * 3600);

    return .{
        .access_token = at_v.string,
        .expires_in = exp,
    };
}

pub fn parseEntitlementsHasJava(a: std.mem.Allocator, status: std.http.Status, raw_json: []const u8) !bool {
    if (status == .unauthorized) return Error.AuthFailed;
    if (status != .ok) return Error.AuthFailed;

    const parsed = std.json.parseFromSlice(std.json.Value, a, raw_json, .{}) catch {
        return Error.InvalidAuthResponse;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return Error.InvalidAuthResponse;

    const items_v = parsed.value.object.get("items") orelse return false;
    if (items_v != .array) return Error.InvalidAuthResponse;

    for (items_v.array.items) |item| {
        if (item != .object) continue;
        const name_v = item.object.get("name") orelse continue;
        if (name_v != .string) continue;
        if (std.mem.eql(u8, name_v.string, "game_minecraft") or
            std.mem.eql(u8, name_v.string, "product_minecraft") or
            std.mem.eql(u8, name_v.string, "product_game_pass_pc") or
            std.mem.eql(u8, name_v.string, "product_game_pass_ultimate"))
        {
            return true;
        }
    }
    return false;
}

/// Arena-allocated; caller owns returned slices via `a`.
pub fn parseMinecraftProfileResponse(a: std.mem.Allocator, status: std.http.Status, raw_json: []const u8) !MinecraftProfile {
    if (status == .not_found) return Error.MinecraftProfileMissing;
    if (status == .unauthorized) return Error.AuthFailed;
    if (status != .ok) return Error.AuthFailed;

    const val = std.json.parseFromSliceLeaky(std.json.Value, a, raw_json, .{}) catch {
        return Error.InvalidAuthResponse;
    };
    if (val != .object) return Error.InvalidAuthResponse;
    const obj = val.object;

    const id_v = obj.get("id") orelse return Error.InvalidAuthResponse;
    const name_v = obj.get("name") orelse return Error.InvalidAuthResponse;
    if (id_v != .string or name_v != .string) return Error.InvalidAuthResponse;
    if (id_v.string.len == 0 or name_v.string.len == 0) return Error.InvalidAuthResponse;

    return .{
        .id = id_v.string,
        .name = name_v.string,
    };
}

fn finishXboxToMinecraft(
    eng: *engine_mod.Engine,
    a: std.mem.Allocator,
    client_id: []const u8,
    mode: MicrosoftEndpointMode,
    oauth: OAuthTokens,
    check_entitlements: bool,
) !Account {
    const io = eng.io();
    if (eng.isCancelled()) return error.Canceled;

    eng.emitStage("Authenticating with Xbox Live");
    const rps_ticket_alloc: ?[]u8 = if (mode == .entra_v2)
        try std.fmt.allocPrint(a, "d={s}", .{oauth.access_token})
    else
        null;
    defer if (rps_ticket_alloc) |buf| std.crypto.secureZero(u8, buf);
    const rps_ticket = rps_ticket_alloc orelse oauth.access_token;

    var xbl_body_w = std.Io.Writer.Allocating.init(a);
    defer {
        std.crypto.secureZero(u8, xbl_body_w.writer.buffer[0..xbl_body_w.writer.end]);
        xbl_body_w.deinit();
    }
    try xbl_body_w.writer.print(
        "{{\"Properties\":{{\"AuthMethod\":\"RPS\",\"SiteName\":\"user.auth.xboxlive.com\",\"RpsTicket\":{f}}},\"RelyingParty\":\"http://auth.xboxlive.com\",\"TokenType\":\"JWT\"}}",
        .{std.json.fmt(rps_ticket, .{})},
    );

    const xbl_resp = try http.postJsonWithCancel(a, io, XBL_AUTH_URL, xbl_body_w.written(), &.{
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "x-xbl-contract-version", .value = "1" },
    }, &eng.cancelled);
    defer std.crypto.secureZero(u8, xbl_resp.body);
    const xbl_tok = try parseXboxAuthResponse(a, xbl_resp.status, xbl_resp.body);

    if (eng.isCancelled()) return error.Canceled;

    eng.emitStage("Authorizing XSTS token");
    var xsts_body_w = std.Io.Writer.Allocating.init(a);
    defer {
        std.crypto.secureZero(u8, xsts_body_w.writer.buffer[0..xsts_body_w.writer.end]);
        xsts_body_w.deinit();
    }
    try xsts_body_w.writer.print(
        "{{\"Properties\":{{\"SandboxId\":\"RETAIL\",\"UserTokens\":[{f}]}},\"RelyingParty\":\"rp://api.minecraftservices.com/\",\"TokenType\":\"JWT\"}}",
        .{std.json.fmt(xbl_tok.token, .{})},
    );

    const xsts_resp = try http.postJsonWithCancel(a, io, XSTS_AUTH_URL, xsts_body_w.written(), &.{
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "x-xbl-contract-version", .value = "1" },
    }, &eng.cancelled);
    defer std.crypto.secureZero(u8, xsts_resp.body);
    const xsts_tok = try parseXboxAuthResponse(a, xsts_resp.status, xsts_resp.body);

    if (eng.isCancelled()) return error.Canceled;

    eng.emitStage("Logging in to Minecraft Services");
    const identity_token = try std.fmt.allocPrint(a, "XBL3.0 x={s};{s}", .{ xsts_tok.uhs, xsts_tok.token });
    defer std.crypto.secureZero(u8, identity_token);
    var mc_body_w = std.Io.Writer.Allocating.init(a);
    defer {
        std.crypto.secureZero(u8, mc_body_w.writer.buffer[0..mc_body_w.writer.end]);
        mc_body_w.deinit();
    }
    try mc_body_w.writer.print("{{\"identityToken\":{f}}}", .{std.json.fmt(identity_token, .{})});

    const mc_resp = try http.postJsonWithCancel(a, io, MC_XBOX_LOGIN_URL, mc_body_w.written(), &.{
        .{ .name = "Accept", .value = "application/json" },
    }, &eng.cancelled);
    defer std.crypto.secureZero(u8, mc_resp.body);
    const mc_login = try parseMinecraftLoginResponse(a, mc_resp.status, mc_resp.body);

    if (eng.isCancelled()) return error.Canceled;

    const bearer = try std.fmt.allocPrint(a, "Bearer {s}", .{mc_login.access_token});
    defer std.crypto.secureZero(u8, bearer);
    const auth_headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = bearer },
        .{ .name = "Accept", .value = "application/json" },
    };

    if (check_entitlements) {
        eng.emitStage("Checking Minecraft ownership");
        const ent_resp = try http.getWithHeadersWithCancel(a, io, MC_ENTITLEMENTS_URL, &auth_headers, &eng.cancelled);
        defer std.crypto.secureZero(u8, ent_resp.body);
        if (!try parseEntitlementsHasJava(a, ent_resp.status, ent_resp.body)) {
            return Error.MinecraftNotOwned;
        }
    }

    if (eng.isCancelled()) return error.Canceled;

    eng.emitStage("Fetching Minecraft profile");
    const prof_resp = try http.getWithHeadersWithCancel(a, io, MC_PROFILE_URL, &auth_headers, &eng.cancelled);
    defer std.crypto.secureZero(u8, prof_resp.body);
    const profile = try parseMinecraftProfileResponse(a, prof_resp.status, prof_resp.body);

    const now_sec = std.Io.Timestamp.now(io, .real).toSeconds();
    const expires_at = now_sec + @as(i64, @intCast(mc_login.expires_in));

    const username_owned = try eng.allocator.dupe(u8, profile.name);
    errdefer eng.allocator.free(username_owned);

    const uuid_owned = try formatDashedUuid(eng.allocator, profile.id);
    errdefer eng.allocator.free(uuid_owned);

    const access_owned = try eng.allocator.dupe(u8, mc_login.access_token);
    errdefer {
        std.crypto.secureZero(u8, access_owned);
        eng.allocator.free(access_owned);
    }

    const refresh_owned: ?[]u8 = if (oauth.refresh_token) |rt|
        try eng.allocator.dupe(u8, rt)
    else
        null;
    errdefer if (refresh_owned) |rt| {
        std.crypto.secureZero(u8, rt);
        eng.allocator.free(rt);
    };

    const cid_owned = try eng.allocator.dupe(u8, client_id);
    errdefer eng.allocator.free(cid_owned);

    return .{
        .provider = .microsoft,
        .username = username_owned,
        .uuid = uuid_owned,
        .access_token = access_owned,
        .refresh_token = refresh_owned,
        .custom_auth_url = null,
        .client_id = cid_owned,
        .expires_at = expires_at,
    };
}

/// Performs interactive Microsoft OAuth2 Device Code authentication, followed
/// by Xbox Live, XSTS, Minecraft Services login, and profile retrieval.
pub fn loginMicrosoft(eng: *engine_mod.Engine, opts: MicrosoftAuthOptions) !Account {
    eng.resetCancel();
    const io = eng.io();

    var arena: std.heap.ArenaAllocator = .init(eng.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw_cid = opts.client_id orelse "";
    const client_id = if (raw_cid.len > 0) raw_cid else DEFAULT_MS_CLIENT_ID;
    const mode = resolveEndpointMode(client_id, opts.endpoint_mode);

    eng.emitStage("Requesting Microsoft device code");

    const device_url = if (mode == .entra_v2) ENTRA_DEVICE_URL else LIVE_DEVICE_URL;
    const token_url = if (mode == .entra_v2) ENTRA_TOKEN_URL else LIVE_TOKEN_URL;
    const scope = if (mode == .entra_v2) ENTRA_SCOPE else LIVE_SCOPE;

    const dev_form = if (mode == .entra_v2)
        try buildFormBody(a, &.{
            .{ "client_id", client_id },
            .{ "scope", scope },
        })
    else
        try buildFormBody(a, &.{
            .{ "client_id", client_id },
            .{ "scope", scope },
            .{ "response_type", "device_code" },
        });

    const dev_resp = try http.postFormWithCancel(a, io, device_url, dev_form, &eng.cancelled);
    defer std.crypto.secureZero(u8, dev_resp.body);
    if (dev_resp.status != .ok) return Error.AuthFailed;

    const info = try parseDeviceCodeResponse(a, dev_resp.body);

    if (opts.on_device_code) |cb| {
        cb(info, opts.userdata);
    }

    var code_json_w = std.Io.Writer.Allocating.init(a);
    defer code_json_w.deinit();
    try code_json_w.writer.print(
        "{{\"verification_uri\":{f},\"user_code\":{f},\"expires_in\":{d},\"interval\":{d}}}",
        .{
            std.json.fmt(info.verification_uri, .{}),
            std.json.fmt(info.user_code, .{}),
            info.expires_in,
            info.interval,
        },
    );
    eng.emit(.{
        .type = .auth_code,
        .current = info.interval,
        .total = info.expires_in,
        .text = code_json_w.written(),
    });

    const stage_msg = try std.fmt.allocPrint(
        a,
        "Waiting for Microsoft sign-in at {s} with code {s}",
        .{ info.verification_uri, info.user_code },
    );
    eng.emitStage(stage_msg);

    const start_sec = std.Io.Timestamp.now(io, .real).toSeconds();
    const deadline_sec = start_sec + @as(i64, @intCast(info.expires_in));
    var interval_sec: u64 = @max(info.interval, 1);

    const poll_form = try buildFormBody(a, &.{
        .{ "grant_type", "urn:ietf:params:oauth:grant-type:device_code" },
        .{ "client_id", client_id },
        .{ "device_code", info.device_code },
    });
    defer std.crypto.secureZero(u8, poll_form);

    var ready_body: ?[]u8 = null;
    defer if (ready_body) |b| std.crypto.secureZero(u8, b);

    var elapsed_sleep_sec: u64 = 0;
    const oauth_tokens: OAuthTokens = while (true) {
        if (eng.isCancelled()) return error.Canceled;

        const now_sec = std.Io.Timestamp.now(io, .real).toSeconds();
        if (now_sec >= deadline_sec or elapsed_sleep_sec >= info.expires_in) {
            return Error.AuthExpired;
        }

        // Sleep in 250ms slices so cancellation stays responsive.
        const slices: usize = @intCast(interval_sec * 4);
        for (0..slices) |_| {
            if (eng.isCancelled()) return error.Canceled;
            std.Io.sleep(io, .fromMilliseconds(250), .awake) catch {};
        }
        elapsed_sleep_sec += interval_sec;

        if (eng.isCancelled()) return error.Canceled;

        const poll_resp = try http.postFormWithCancel(a, io, token_url, poll_form, &eng.cancelled);
        const step = parseTokenPollStep(a, poll_resp.status, poll_resp.body) catch |err| {
            std.crypto.secureZero(u8, poll_resp.body);
            return err;
        };
        switch (step) {
            .pending => {
                std.crypto.secureZero(u8, poll_resp.body);
                continue;
            },
            .slow_down => {
                std.crypto.secureZero(u8, poll_resp.body);
                interval_sec = @min(interval_sec + 5, 60);
                continue;
            },
            .ready => |toks| {
                ready_body = poll_resp.body;
                break toks;
            },
        }
    };

    return try finishXboxToMinecraft(eng, a, client_id, mode, oauth_tokens, opts.check_entitlements);
}

fn refreshMicrosoftInternal(
    eng: *engine_mod.Engine,
    refresh_token: []const u8,
    client_id_opt: ?[]const u8,
    check_entitlements: bool,
    reset_cancel: bool,
) !Account {
    if (refresh_token.len == 0) return Error.AuthFailed;
    if (reset_cancel) eng.resetCancel();
    if (eng.isCancelled()) return error.Canceled;
    const io = eng.io();

    var arena: std.heap.ArenaAllocator = .init(eng.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw_cid = client_id_opt orelse "";
    const client_id = if (raw_cid.len > 0) raw_cid else DEFAULT_MS_CLIENT_ID;
    const mode = resolveEndpointMode(client_id, .auto);

    eng.emitStage("Refreshing Microsoft OAuth token");

    const token_url = if (mode == .entra_v2) ENTRA_TOKEN_URL else LIVE_TOKEN_URL;
    const scope = if (mode == .entra_v2) ENTRA_SCOPE else LIVE_SCOPE;

    const form = try buildFormBody(a, &.{
        .{ "grant_type", "refresh_token" },
        .{ "client_id", client_id },
        .{ "scope", scope },
        .{ "refresh_token", refresh_token },
    });
    defer std.crypto.secureZero(u8, form);

    const resp = try http.postFormWithCancel(a, io, token_url, form, &eng.cancelled);
    defer std.crypto.secureZero(u8, resp.body);
    const step = try parseTokenPollStep(a, resp.status, resp.body);
    const oauth = switch (step) {
        .ready => |t| t,
        else => return Error.AuthFailed,
    };

    const effective_oauth: OAuthTokens = .{
        .access_token = oauth.access_token,
        .refresh_token = oauth.refresh_token orelse refresh_token,
        .expires_in = oauth.expires_in,
    };

    return try finishXboxToMinecraft(eng, a, client_id, mode, effective_oauth, check_entitlements);
}

pub fn refreshMicrosoft(
    eng: *engine_mod.Engine,
    refresh_token: []const u8,
    client_id_opt: ?[]const u8,
    check_entitlements: bool,
) !Account {
    return refreshMicrosoftInternal(eng, refresh_token, client_id_opt, check_entitlements, true);
}

fn isLoopbackHttpUrl(url: []const u8) bool {
    if (!std.mem.startsWith(u8, url, "http://")) return false;
    const rest = url["http://".len..];
    if (std.mem.startsWith(u8, rest, "[::1]")) {
        const after = rest["[::1]".len..];
        return after.len == 0 or after[0] == ':' or after[0] == '/' or after[0] == '?' or after[0] == '#';
    }
    const end = std.mem.indexOfAny(u8, rest, ":/?#") orelse rest.len;
    const host = rest[0..end];
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "127.0.0.1");
}

pub fn normalizeAuthServerUrl(allocator: std.mem.Allocator, raw_url: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw_url, " \t\r\n");
    if (trimmed.len == 0) return Error.UnsafeAuthUrl;

    for (trimmed) |c| {
        if (c <= 0x20 or c == '"' or c == '\'' or c == '\\' or c == 0x7f) {
            return Error.UnsafeAuthUrl;
        }
    }

    if (std.mem.indexOf(u8, trimmed, "://")) |idx| {
        const scheme = trimmed[0..idx];
        const rest = trimmed[idx + 3 ..];
        const host_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
        if (host_end == 0 or std.mem.indexOfScalar(u8, rest[0..host_end], '@') != null) {
            return Error.UnsafeAuthUrl;
        }

        if (std.ascii.eqlIgnoreCase(scheme, "https")) {
            return try std.fmt.allocPrint(allocator, "https://{s}", .{rest});
        }
        if (std.ascii.eqlIgnoreCase(scheme, "http")) {
            const lower_url = try std.fmt.allocPrint(allocator, "http://{s}", .{rest});
            if (!isLoopbackHttpUrl(lower_url)) {
                allocator.free(lower_url);
                return Error.UnsafeAuthUrl;
            }
            return lower_url;
        }
        return Error.UnsafeAuthUrl;
    }

    const host_end = std.mem.indexOfAny(u8, trimmed, "/?#") orelse trimmed.len;
    if (host_end == 0 or std.mem.indexOfScalar(u8, trimmed[0..host_end], '@') != null) {
        return Error.UnsafeAuthUrl;
    }

    return try std.fmt.allocPrint(allocator, "https://{s}", .{trimmed});
}

/// Resolves the Yggdrasil API entrypoint using the authlib-injector ALI spec
/// (`X-Authlib-Injector-API-Location` header + HTTP redirects).
pub fn resolveAuthlibApiUrl(allocator: std.mem.Allocator, io: std.Io, raw_url: []const u8) ![]u8 {
    return resolveAuthlibApiUrlWithCancel(allocator, io, raw_url, null);
}

pub fn resolveAuthlibApiUrlWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    raw_url: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) ![]u8 {
    const normalized = try normalizeAuthServerUrl(allocator, raw_url);
    defer allocator.free(normalized);

    const probe = try http.probeRedirectAndHeaderWithCancel(
        allocator,
        io,
        normalized,
        "x-authlib-injector-api-location",
        cancel_flag,
    );
    defer probe.deinit(allocator);

    if (probe.header_value) |ali| {
        const raw_resolved = try http.resolveRelativeUrl(allocator, probe.final_url, ali);
        defer allocator.free(raw_resolved);

        const resolved = try normalizeAuthServerUrl(allocator, raw_resolved);
        errdefer allocator.free(resolved);

        if (std.ascii.startsWithIgnoreCase(probe.final_url, "https://") and
            !std.ascii.startsWithIgnoreCase(resolved, "https://"))
        {
            return Error.UnsafeAuthUrl;
        }
        return resolved;
    }

    return try normalizeAuthServerUrl(allocator, probe.final_url);
}

/// Arena-allocated; caller owns returned slices via `a`.
pub fn parseAuthlibLatestArtifact(a: std.mem.Allocator, raw_json: []const u8) !AuthlibArtifactInfo {
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, raw_json, .{}) catch {
        return Error.AuthlibInjectorFailed;
    };
    if (val != .object) return Error.AuthlibInjectorFailed;
    const obj = val.object;

    const build_v = obj.get("build_number") orelse return Error.AuthlibInjectorFailed;
    const ver_v = obj.get("version") orelse return Error.AuthlibInjectorFailed;
    const url_v = obj.get("download_url") orelse return Error.AuthlibInjectorFailed;
    const csum_v = obj.get("checksums") orelse return Error.AuthlibInjectorFailed;

    if (build_v != .integer or build_v.integer < 0) return Error.AuthlibInjectorFailed;
    if (ver_v != .string or url_v != .string or csum_v != .object) return Error.AuthlibInjectorFailed;

    const sha_v = csum_v.object.get("sha256") orelse return Error.AuthlibInjectorFailed;
    if (sha_v != .string or sha_v.string.len != 64) return Error.AuthlibInjectorFailed;

    return .{
        .build_number = @intCast(build_v.integer),
        .version = ver_v.string,
        .download_url = url_v.string,
        .sha256 = sha_v.string,
    };
}

fn verifyFileSha256(io: std.Io, path: []const u8, expected_hex: []const u8) bool {
    if (expected_hex.len != 64) return false;
    const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch return false;
    defer file.close(io);

    var read_buf: [8192]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    const reader = &fr.interface;

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    while (true) {
        var chunk: [8192]u8 = undefined;
        const n = reader.readSliceShort(&chunk) catch return false;
        if (n == 0) break;
        hasher.update(chunk[0..n]);
    }

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const actual_hex = std.fmt.bytesToHex(digest, .lower);
    return std.ascii.eqlIgnoreCase(&actual_hex, expected_hex);
}

const AuthlibStamp = struct {
    build_number: u64,
    sha256: []const u8,
};

fn parseAuthlibStamp(raw_stamp: ?[]const u8) ?AuthlibStamp {
    const raw = raw_stamp orelse return null;
    const trimmed = std.mem.trimEnd(u8, raw, "\r\n ");
    const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return null;
    const build = std.fmt.parseInt(u64, trimmed[0..colon], 10) catch return null;
    const sha = trimmed[colon + 1 ..];
    if (sha.len != 64) return null;
    return .{ .build_number = build, .sha256 = sha };
}

fn verifyCachedAuthlib(io: std.Io, cached_stamp: ?[]const u8, jar_path: []const u8) bool {
    const parsed = parseAuthlibStamp(cached_stamp) orelse return false;
    return verifyFileSha256(io, jar_path, parsed.sha256);
}

fn resolveCachedAuthlibJar(a: std.mem.Allocator, io: std.Io, dir_path: []const u8, cached_stamp: ?[]const u8) ?[]const u8 {
    const parsed = parseAuthlibStamp(cached_stamp) orelse return null;
    const versioned = std.fmt.allocPrint(a, "{s}/authlib-injector-{d}.jar", .{ dir_path, parsed.build_number }) catch return null;
    if (verifyFileSha256(io, versioned, parsed.sha256)) return versioned;
    const legacy = std.fmt.allocPrint(a, "{s}/authlib-injector.jar", .{dir_path}) catch return null;
    if (verifyFileSha256(io, legacy, parsed.sha256)) return legacy;
    return null;
}

/// Verifies and returns the already-cached `authlib-injector` JAR without network access.
pub fn ensureAuthlibInjectorCached(eng: *engine_mod.Engine) ![]u8 {
    if (eng.isCancelled()) return error.Canceled;
    const io = eng.io();

    var arena: std.heap.ArenaAllocator = .init(eng.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dir_path = try std.fmt.allocPrint(a, "{s}/authlib-injector", .{eng.root_dir});
    const stamp_path = try std.fmt.allocPrint(a, "{s}/.zigniter-stamp", .{dir_path});

    const cached_stamp: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(
        io,
        stamp_path,
        a,
        .limited(256),
    ) catch null;

    if (resolveCachedAuthlibJar(a, io, dir_path, cached_stamp)) |jar_path| {
        return try eng.allocator.dupe(u8, jar_path);
    }
    return Error.AuthlibInjectorFailed;
}

fn acquireAuthlibLock(io: std.Io, dir_path: []const u8, cancel_flag: *const std.atomic.Value(bool)) !std.Io.File {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir_path);
    var path_buf: [512]u8 = undefined;
    const lock_path = try std.fmt.bufPrint(&path_buf, "{s}/.zigniter.lock", .{dir_path});
    return while (true) {
        if (cancel_flag.load(.acquire)) return error.Canceled;
        break cwd.createFile(io, lock_path, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.WouldBlock => {
                try std.Io.sleep(io, .fromMilliseconds(100), .awake);
                continue;
            },
            else => return err,
        };
    };
}

/// Ensures `authlib-injector` JAR is present and SHA-256 verified under `<root>/authlib-injector/`.
/// Uses build-versioned JAR filenames + file locking so concurrent launches or running Windows JVMs do not conflict.
pub fn ensureAuthlibInjector(eng: *engine_mod.Engine) ![]u8 {
    if (eng.isCancelled()) return error.Canceled;
    const io = eng.io();

    var arena: std.heap.ArenaAllocator = .init(eng.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dir_path = try std.fmt.allocPrint(a, "{s}/authlib-injector", .{eng.root_dir});
    const stamp_path = try std.fmt.allocPrint(a, "{s}/.zigniter-stamp", .{dir_path});

    const lock = try acquireAuthlibLock(io, dir_path, &eng.cancelled);
    defer lock.close(io);

    const cached_stamp: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(
        io,
        stamp_path,
        a,
        .limited(256),
    ) catch null;

    const meta_raw = http.fetchBytesWithCancel(a, io, AUTHLIB_LATEST_URL, &eng.cancelled) catch |err| {
        if (err == error.Canceled or eng.isCancelled()) return error.Canceled;
        if (resolveCachedAuthlibJar(a, io, dir_path, cached_stamp)) |cached_jar| {
            return try eng.allocator.dupe(u8, cached_jar);
        }
        return err;
    };

    const art = parseAuthlibLatestArtifact(a, meta_raw) catch |err| {
        if (resolveCachedAuthlibJar(a, io, dir_path, cached_stamp)) |cached_jar| {
            return try eng.allocator.dupe(u8, cached_jar);
        }
        return err;
    };

    const jar_path = try std.fmt.allocPrint(a, "{s}/authlib-injector-{d}.jar", .{ dir_path, art.build_number });
    const expected_stamp = try std.fmt.allocPrint(a, "{d}:{s}", .{ art.build_number, art.sha256 });
    const up_to_date = if (cached_stamp) |st|
        std.mem.eql(u8, std.mem.trimEnd(u8, st, "\r\n "), expected_stamp) and verifyFileSha256(io, jar_path, art.sha256)
    else
        verifyFileSha256(io, jar_path, art.sha256);

    if (up_to_date) {
        try http.writeFileAtomic(a, io, stamp_path, expected_stamp);
        return try eng.allocator.dupe(u8, jar_path);
    }

    var stage_buf: [160]u8 = undefined;
    const stage_msg = try std.fmt.bufPrint(
        &stage_buf,
        "Downloading authlib-injector v{s} (build {d})",
        .{ art.version, art.build_number },
    );
    eng.emitStage(stage_msg);

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir_path);

    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try std.fmt.allocPrint(a, "{s}.{s}.tmp", .{ jar_path, &rand_hex });
    defer cwd.deleteFile(io, tmp_path) catch {};

    const dl = http.downloadToFileWithOptions(a, io, art.download_url, tmp_path, .{
        .cancel_flag = &eng.cancelled,
    }) catch |err| {
        if (err == error.Canceled or eng.isCancelled()) return error.Canceled;
        if (resolveCachedAuthlibJar(a, io, dir_path, cached_stamp)) |cached_jar| {
            return try eng.allocator.dupe(u8, cached_jar);
        }
        return err;
    };
    const actual_sha256 = std.fmt.bytesToHex(dl.sha256, .lower);
    if (!std.ascii.eqlIgnoreCase(&actual_sha256, art.sha256)) {
        return java.Error.Sha256Mismatch;
    }

    cwd.rename(tmp_path, cwd, jar_path, io) catch |err| switch (err) {
        error.AccessDenied => {
            if (verifyFileSha256(io, jar_path, art.sha256)) {
                try http.writeFileAtomic(a, io, stamp_path, expected_stamp);
                return try eng.allocator.dupe(u8, jar_path);
            }
            if (resolveCachedAuthlibJar(a, io, dir_path, cached_stamp)) |cached_jar| {
                return try eng.allocator.dupe(u8, cached_jar);
            }
            return err;
        },
        else => return err,
    };
    try http.writeFileAtomic(a, io, stamp_path, expected_stamp);

    return try eng.allocator.dupe(u8, jar_path);
}

/// Fetches the Yggdrasil server's root metadata JSON and encodes it as base64
/// for `-Dauthlibinjector.yggdrasil.prefetched=<b64>`.
pub fn fetchPrefetchedMetadataB64(allocator: std.mem.Allocator, io: std.Io, api_url: []const u8) ![]u8 {
    return fetchPrefetchedMetadataB64WithCancel(allocator, io, api_url, null);
}

pub fn fetchPrefetchedMetadataB64WithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    api_url: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) ![]u8 {
    const raw = try http.fetchBytesWithCancel(allocator, io, api_url, cancel_flag);
    defer allocator.free(raw);

    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return Error.InvalidAuthResponse;

    const enc_len = std.base64.standard.Encoder.calcSize(trimmed.len);
    const buf = try allocator.alloc(u8, enc_len);
    _ = std.base64.standard.Encoder.encode(buf, trimmed);
    return buf;
}

fn prefetchedCachePath(allocator: std.mem.Allocator, root_dir: []const u8, api_url: []const u8) ![]u8 {
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(api_url, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return try std.fmt.allocPrint(allocator, "{s}/authlib-injector/prefetched_{s}.b64", .{ root_dir, &hex });
}

/// Returns base64-encoded Yggdrasil root metadata, caching it under `<root>/authlib-injector/`
/// for offline launches.
pub fn ensurePrefetchedMetadataB64(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    api_url: []const u8,
    offline: bool,
) ?[]u8 {
    return ensurePrefetchedMetadataB64WithCancel(allocator, io, root_dir, api_url, offline, null);
}

pub fn ensurePrefetchedMetadataB64WithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    api_url: []const u8,
    offline: bool,
    cancel_flag: ?*const std.atomic.Value(bool),
) ?[]u8 {
    const cache_path = prefetchedCachePath(allocator, root_dir, api_url) catch return null;
    defer allocator.free(cache_path);

    if (!offline) {
        if (fetchPrefetchedMetadataB64WithCancel(allocator, io, api_url, cancel_flag)) |b64| {
            http.writeFileAtomic(allocator, io, cache_path, b64) catch {};
            return b64;
        } else |err| {
            if (err == error.Canceled) return null;
        }
    }

    const cached = std.Io.Dir.cwd().readFileAlloc(
        io,
        cache_path,
        allocator,
        .limited(1024 * 1024),
    ) catch return null;
    const trimmed = std.mem.trim(u8, cached, " \t\r\n");
    if (trimmed.len == 0) {
        allocator.free(cached);
        return null;
    }
    if (trimmed.ptr == cached.ptr and trimmed.len == cached.len) return cached;
    const copy = allocator.dupe(u8, trimmed) catch {
        allocator.free(cached);
        return null;
    };
    allocator.free(cached);
    return copy;
}

const YggdrasilParsed = struct {
    access_token: []const u8,
    client_token: ?[]const u8,
    profile_id: []const u8,
    profile_name: []const u8,
};

/// Arena-allocated; caller owns returned slices via `a`.
pub fn parseYggdrasilAuthResponse(a: std.mem.Allocator, status: std.http.Status, raw_json: []const u8) !YggdrasilParsed {
    const val = std.json.parseFromSliceLeaky(std.json.Value, a, raw_json, .{}) catch {
        return Error.InvalidAuthResponse;
    };
    if (val != .object) return Error.InvalidAuthResponse;
    const obj = val.object;

    if (status != .ok) {
        return Error.AuthFailed;
    }
    if (obj.get("error")) |ev| {
        if (ev != .null) return Error.AuthFailed;
    }

    const at_v = obj.get("accessToken") orelse return Error.InvalidAuthResponse;
    if (at_v != .string or at_v.string.len == 0) return Error.InvalidAuthResponse;

    const ct: ?[]const u8 = if (obj.get("clientToken")) |ct_v|
        (if (ct_v == .string and ct_v.string.len > 0) ct_v.string else null)
    else
        null;

    var prof_obj_opt: ?std.json.ObjectMap = null;
    if (obj.get("selectedProfile")) |sp| {
        if (sp == .object) prof_obj_opt = sp.object;
    }
    if (prof_obj_opt == null) {
        if (obj.get("availableProfiles")) |ap| {
            if (ap == .array and ap.array.items.len > 0 and ap.array.items[0] == .object) {
                prof_obj_opt = ap.array.items[0].object;
            }
        }
    }

    const prof = prof_obj_opt orelse return Error.NoProfileSelected;
    const id_v = prof.get("id") orelse return Error.NoProfileSelected;
    const name_v = prof.get("name") orelse return Error.NoProfileSelected;
    if (id_v != .string or name_v != .string) return Error.InvalidAuthResponse;

    return .{
        .access_token = at_v.string,
        .client_token = ct,
        .profile_id = id_v.string,
        .profile_name = name_v.string,
    };
}

fn buildAccountFromYggdrasil(
    allocator: std.mem.Allocator,
    parsed: YggdrasilParsed,
    api_url: []const u8,
) !Account {
    const username_owned = try allocator.dupe(u8, parsed.profile_name);
    errdefer allocator.free(username_owned);

    const uuid_owned = try formatDashedUuid(allocator, parsed.profile_id);
    errdefer allocator.free(uuid_owned);

    const access_owned = try allocator.dupe(u8, parsed.access_token);
    errdefer {
        std.crypto.secureZero(u8, access_owned);
        allocator.free(access_owned);
    }

    const refresh_owned: ?[]u8 = if (parsed.client_token) |ct|
        try allocator.dupe(u8, ct)
    else
        null;
    errdefer if (refresh_owned) |rt| {
        std.crypto.secureZero(u8, rt);
        allocator.free(rt);
    };

    const url_owned = try allocator.dupe(u8, api_url);
    errdefer allocator.free(url_owned);

    return .{
        .provider = .yggdrasil,
        .username = username_owned,
        .uuid = uuid_owned,
        .access_token = access_owned,
        .refresh_token = refresh_owned,
        .custom_auth_url = url_owned,
        .client_id = null,
        .expires_at = 0,
    };
}

pub fn authenticateYggdrasil(
    eng: *engine_mod.Engine,
    server_url: []const u8,
    username: []const u8,
    password: []const u8,
) !Account {
    eng.resetCancel();
    const io = eng.io();

    var arena: std.heap.ArenaAllocator = .init(eng.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    eng.emitStage("Resolving Yggdrasil authentication server");
    const api_url = try resolveAuthlibApiUrlWithCancel(a, io, server_url, &eng.cancelled);
    const base = std.mem.trimEnd(u8, api_url, "/");
    const endpoint = try std.fmt.allocPrint(a, "{s}/authserver/authenticate", .{base});

    if (eng.isCancelled()) return error.Canceled;

    eng.emitStage("Authenticating with Yggdrasil server");
    var body_w = std.Io.Writer.Allocating.init(a);
    defer {
        std.crypto.secureZero(u8, body_w.writer.buffer[0..body_w.writer.end]);
        body_w.deinit();
    }
    try body_w.writer.print(
        "{{\"agent\":{{\"name\":\"Minecraft\",\"version\":1}},\"username\":{f},\"password\":{f},\"requestUser\":false}}",
        .{ std.json.fmt(username, .{}), std.json.fmt(password, .{}) },
    );

    const resp = try http.postJsonWithCancel(a, io, endpoint, body_w.written(), &.{
        .{ .name = "Accept", .value = "application/json" },
    }, &eng.cancelled);
    defer std.crypto.secureZero(u8, resp.body);
    const parsed = try parseYggdrasilAuthResponse(a, resp.status, resp.body);
    return try buildAccountFromYggdrasil(eng.allocator, parsed, api_url);
}

fn refreshYggdrasilInternal(
    eng: *engine_mod.Engine,
    server_url: []const u8,
    access_token: []const u8,
    client_token: ?[]const u8,
    reset_cancel: bool,
) !Account {
    if (access_token.len == 0) return Error.AuthFailed;
    if (reset_cancel) eng.resetCancel();
    if (eng.isCancelled()) return error.Canceled;
    const io = eng.io();

    var arena: std.heap.ArenaAllocator = .init(eng.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    eng.emitStage("Refreshing Yggdrasil session");
    const api_url = try resolveAuthlibApiUrlWithCancel(a, io, server_url, &eng.cancelled);
    const base = std.mem.trimEnd(u8, api_url, "/");
    const endpoint = try std.fmt.allocPrint(a, "{s}/authserver/refresh", .{base});

    var body_w = std.Io.Writer.Allocating.init(a);
    defer {
        std.crypto.secureZero(u8, body_w.writer.buffer[0..body_w.writer.end]);
        body_w.deinit();
    }
    if (client_token) |ct| {
        if (ct.len > 0) {
            try body_w.writer.print(
                "{{\"accessToken\":{f},\"clientToken\":{f},\"requestUser\":false}}",
                .{ std.json.fmt(access_token, .{}), std.json.fmt(ct, .{}) },
            );
        } else {
            try body_w.writer.print(
                "{{\"accessToken\":{f},\"requestUser\":false}}",
                .{std.json.fmt(access_token, .{})},
            );
        }
    } else {
        try body_w.writer.print(
            "{{\"accessToken\":{f},\"requestUser\":false}}",
            .{std.json.fmt(access_token, .{})},
        );
    }

    const resp = try http.postJsonWithCancel(a, io, endpoint, body_w.written(), &.{
        .{ .name = "Accept", .value = "application/json" },
    }, &eng.cancelled);
    defer std.crypto.secureZero(u8, resp.body);
    const parsed = try parseYggdrasilAuthResponse(a, resp.status, resp.body);
    return try buildAccountFromYggdrasil(eng.allocator, parsed, api_url);
}

pub fn refreshYggdrasil(
    eng: *engine_mod.Engine,
    server_url: []const u8,
    access_token: []const u8,
    client_token: ?[]const u8,
) !Account {
    return refreshYggdrasilInternal(eng, server_url, access_token, client_token, true);
}

pub fn validateYggdrasil(
    allocator: std.mem.Allocator,
    io: std.Io,
    server_url: []const u8,
    access_token: []const u8,
    client_token: ?[]const u8,
) !bool {
    return validateYggdrasilWithCancel(allocator, io, server_url, access_token, client_token, null);
}

pub fn validateYggdrasilWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    server_url: []const u8,
    access_token: []const u8,
    client_token: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !bool {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const api_url = try resolveAuthlibApiUrlWithCancel(a, io, server_url, cancel_flag);
    const base = std.mem.trimEnd(u8, api_url, "/");
    const endpoint = try std.fmt.allocPrint(a, "{s}/authserver/validate", .{base});

    var body_w = std.Io.Writer.Allocating.init(a);
    defer {
        std.crypto.secureZero(u8, body_w.writer.buffer[0..body_w.writer.end]);
        body_w.deinit();
    }
    if (client_token) |ct| {
        if (ct.len > 0) {
            try body_w.writer.print(
                "{{\"accessToken\":{f},\"clientToken\":{f}}}",
                .{ std.json.fmt(access_token, .{}), std.json.fmt(ct, .{}) },
            );
        } else {
            try body_w.writer.print("{{\"accessToken\":{f}}}", .{std.json.fmt(access_token, .{})});
        }
    } else {
        try body_w.writer.print("{{\"accessToken\":{f}}}", .{std.json.fmt(access_token, .{})});
    }

    const resp = try http.postJsonWithCancel(a, io, endpoint, body_w.written(), &.{
        .{ .name = "Accept", .value = "application/json" },
    }, cancel_flag);
    defer std.crypto.secureZero(u8, resp.body);
    return resp.status == .no_content or resp.status == .ok;
}

fn providerToString(p: AuthProvider) []const u8 {
    return switch (p) {
        .offline => "offline",
        .microsoft => "microsoft",
        .yggdrasil => "yggdrasil",
    };
}

fn providerFromString(s: []const u8) ?AuthProvider {
    if (std.mem.eql(u8, s, "offline")) return .offline;
    if (std.mem.eql(u8, s, "microsoft")) return .microsoft;
    if (std.mem.eql(u8, s, "yggdrasil")) return .yggdrasil;
    return null;
}

pub fn saveAccount(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    account_name: []const u8,
    account: Account,
) !void {
    if (!mojang.isSafeVersionId(account_name)) return mojang.Error.UnsafePath;

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const path = try std.fmt.allocPrint(a, "{s}/accounts/{s}.json", .{ root_dir, account_name });

    var w = std.Io.Writer.Allocating.init(a);
    defer {
        std.crypto.secureZero(u8, w.writer.buffer[0..w.writer.end]);
        w.deinit();
    }

    try w.writer.print(
        "{{\"provider\":{f},\"username\":{f},\"uuid\":{f},\"access_token\":{f},\"expires_at\":{d}",
        .{
            std.json.fmt(providerToString(account.provider), .{}),
            std.json.fmt(account.username, .{}),
            std.json.fmt(account.uuid, .{}),
            std.json.fmt(account.access_token, .{}),
            account.expires_at,
        },
    );
    if (account.refresh_token) |rt| {
        try w.writer.print(",\"refresh_token\":{f}", .{std.json.fmt(rt, .{})});
    }
    if (account.custom_auth_url) |u| {
        try w.writer.print(",\"custom_auth_url\":{f}", .{std.json.fmt(u, .{})});
    }
    if (account.client_id) |cid| {
        try w.writer.print(",\"client_id\":{f}", .{std.json.fmt(cid, .{})});
    }
    try w.writer.writeAll("}\n");

    try http.writeFileAtomicPrivate(a, io, path, w.written());
}

pub fn loadAccount(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    account_name: []const u8,
) !Account {
    if (!mojang.isSafeVersionId(account_name)) return mojang.Error.UnsafePath;

    const path = try std.fmt.allocPrint(allocator, "{s}/accounts/{s}.json", .{ root_dir, account_name });
    defer allocator.free(path);

    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(256 * 1024));
    defer {
        std.crypto.secureZero(u8, raw);
        allocator.free(raw);
    }

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch {
        return Error.InvalidAuthResponse;
    };
    defer parsed.deinit();

    if (parsed.value != .object) return Error.InvalidAuthResponse;
    const obj = parsed.value.object;

    const prov_v = obj.get("provider") orelse return Error.InvalidAuthResponse;
    const user_v = obj.get("username") orelse return Error.InvalidAuthResponse;
    const uuid_v = obj.get("uuid") orelse return Error.InvalidAuthResponse;
    const tok_v = obj.get("access_token") orelse return Error.InvalidAuthResponse;
    if (prov_v != .string or user_v != .string or uuid_v != .string or tok_v != .string) {
        return Error.InvalidAuthResponse;
    }

    const provider = providerFromString(prov_v.string) orelse return Error.InvalidAuthResponse;
    const expires_at: i64 = if (obj.get("expires_at")) |ev|
        (if (ev == .integer) ev.integer else 0)
    else
        0;

    const username_owned = try allocator.dupe(u8, user_v.string);
    errdefer allocator.free(username_owned);

    const uuid_owned = try allocator.dupe(u8, uuid_v.string);
    errdefer allocator.free(uuid_owned);

    const access_owned = try allocator.dupe(u8, tok_v.string);
    errdefer allocator.free(access_owned);

    const refresh_owned: ?[]u8 = if (obj.get("refresh_token")) |rv|
        (if (rv == .string and rv.string.len > 0) try allocator.dupe(u8, rv.string) else null)
    else
        null;
    errdefer if (refresh_owned) |rt| allocator.free(rt);

    const url_owned: ?[]u8 = if (obj.get("custom_auth_url")) |uv|
        (if (uv == .string and uv.string.len > 0) try allocator.dupe(u8, uv.string) else null)
    else
        null;
    errdefer if (url_owned) |u| allocator.free(u);

    const cid_owned: ?[]u8 = if (obj.get("client_id")) |cv|
        (if (cv == .string and cv.string.len > 0) try allocator.dupe(u8, cv.string) else null)
    else
        null;
    errdefer if (cid_owned) |c| allocator.free(c);

    return .{
        .provider = provider,
        .username = username_owned,
        .uuid = uuid_owned,
        .access_token = access_owned,
        .refresh_token = refresh_owned,
        .custom_auth_url = url_owned,
        .client_id = cid_owned,
        .expires_at = expires_at,
    };
}

pub fn listAccounts(allocator: std.mem.Allocator, io: std.Io, root_dir: []const u8) ![][]u8 {
    const dir_path = try std.fmt.allocPrint(allocator, "{s}/accounts", .{root_dir});
    defer allocator.free(dir_path);

    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return try allocator.alloc([]u8, 0),
        else => return err,
    };
    defer dir.close(io);

    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        const stem = entry.name[0 .. entry.name.len - ".json".len];
        if (!mojang.isSafeVersionId(stem)) continue;
        try names.append(allocator, try allocator.dupe(u8, stem));
    }

    std.mem.sort([]u8, names.items, {}, struct {
        fn less(_: void, lhs: []u8, rhs: []u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.less);

    return try names.toOwnedSlice(allocator);
}

pub fn deleteAccount(allocator: std.mem.Allocator, io: std.Io, root_dir: []const u8, account_name: []const u8) !void {
    if (!mojang.isSafeVersionId(account_name)) return mojang.Error.UnsafePath;
    const path = try std.fmt.allocPrint(allocator, "{s}/accounts/{s}.json", .{ root_dir, account_name });
    defer allocator.free(path);
    try std.Io.Dir.cwd().deleteFile(io, path);
}

/// Refreshes an account in-place when expired (Microsoft) or invalid (Yggdrasil).
/// Returns `true` if the account was updated with new tokens.
pub fn ensureFreshAccount(eng: *engine_mod.Engine, account: *Account) !bool {
    if (eng.isCancelled()) return error.Canceled;
    switch (account.provider) {
        .offline => return false,
        .microsoft => {
            if (!account.isExpired(eng.io(), 300)) return false;
            const rt = account.refresh_token orelse return Error.AuthExpired;
            const fresh = try refreshMicrosoftInternal(eng, rt, account.client_id, true, false);
            account.deinit(eng.allocator);
            account.* = fresh;
            return true;
        },
        .yggdrasil => {
            const url = account.custom_auth_url orelse return Error.AuthFailed;
            const valid = validateYggdrasilWithCancel(
                eng.allocator,
                eng.io(),
                url,
                account.access_token,
                account.refresh_token,
                &eng.cancelled,
            ) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => false,
            };
            if (valid) return false;

            const fresh = try refreshYggdrasilInternal(eng, url, account.access_token, account.refresh_token, false);
            account.deinit(eng.allocator);
            account.* = fresh;
            return true;
        },
    }
}

test "formatDashedUuid converts undashed 32-hex and validates input" {
    const a = std.testing.allocator;
    const uuid_a = try formatDashedUuid(a, "853C80EF3C3749FDAA49938B674ADAE6");
    defer a.free(uuid_a);
    try std.testing.expectEqualStrings("853c80ef-3c37-49fd-aa49-938b674adae6", uuid_a);

    const uuid_b = try formatDashedUuid(a, "853c80ef-3c37-49fd-aa49-938b674adae6");
    defer a.free(uuid_b);
    try std.testing.expectEqualStrings("853c80ef-3c37-49fd-aa49-938b674adae6", uuid_b);

    try std.testing.expectError(Error.InvalidUuid, formatDashedUuid(a, "not-a-uuid"));
}

test "resolveEndpointMode distinguishes Live and Entra client IDs" {
    try std.testing.expectEqual(MicrosoftEndpointMode.live_com, resolveEndpointMode(DEFAULT_MS_CLIENT_ID, .auto));
    try std.testing.expectEqual(
        MicrosoftEndpointMode.entra_v2,
        resolveEndpointMode("1e4a2da5-dc9d-4b33-8a46-7e849da21056", .auto),
    );
    try std.testing.expectEqual(MicrosoftEndpointMode.entra_v2, resolveEndpointMode(DEFAULT_MS_CLIENT_ID, .entra_v2));
}

test "buildFormBody percent-encodes scopes and parameters" {
    const body = try buildFormBody(std.testing.allocator, &.{
        .{ "client_id", "00000000441cc96b" },
        .{ "scope", "service::user.auth.xboxlive.com::MBI_SSL" },
    });
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings(
        "client_id=00000000441cc96b&scope=service%3A%3Auser.auth.xboxlive.com%3A%3AMBI_SSL",
        body,
    );
}

test "Microsoft device code, polling, Xbox/XSTS, MC login, entitlements and profile parsing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dc = try parseDeviceCodeResponse(a,
        \\{"user_code":"ABCD-EFGH","device_code":"dev123","verification_uri":"https://www.microsoft.com/link","expires_in":900,"interval":5}
    );
    try std.testing.expectEqualStrings("ABCD-EFGH", dc.user_code);
    try std.testing.expectEqualStrings("https://www.microsoft.com/link", dc.verification_uri);
    try std.testing.expectEqual(@as(u64, 5), dc.interval);

    try std.testing.expectEqual(TokenPollStep.pending, try parseTokenPollStep(a, .bad_request,
        \\{"error":"authorization_pending"}
    ));
    try std.testing.expectEqual(TokenPollStep.slow_down, try parseTokenPollStep(a, .bad_request,
        \\{"error":"slow_down"}
    ));
    try std.testing.expectError(Error.AuthDeclined, parseTokenPollStep(a, .bad_request,
        \\{"error":"authorization_declined"}
    ));
    try std.testing.expectError(Error.AuthExpired, parseTokenPollStep(a, .bad_request,
        \\{"error":"expired_token"}
    ));

    const ready = try parseTokenPollStep(a, .ok,
        \\{"token_type":"Bearer","expires_in":3600,"access_token":"ms_at","refresh_token":"ms_rt"}
    );
    try std.testing.expectEqualStrings("ms_at", ready.ready.access_token);
    try std.testing.expectEqualStrings("ms_rt", ready.ready.refresh_token.?);

    const xbl = try parseXboxAuthResponse(a, .ok,
        \\{"Token":"xbl_tok","DisplayClaims":{"xui":[{"uhs":"1234567890"}]}}
    );
    try std.testing.expectEqualStrings("xbl_tok", xbl.token);
    try std.testing.expectEqualStrings("1234567890", xbl.uhs);

    try std.testing.expectError(Error.XboxAccountMissing, parseXboxAuthResponse(a, .unauthorized,
        \\{"XErr":2148916233}
    ));

    try std.testing.expectError(Error.InvalidAppRegistration, parseMinecraftLoginResponse(a, .forbidden,
        \\{"errorMessage":"Invalid app registration"}
    ));
    const mc = try parseMinecraftLoginResponse(a, .ok,
        \\{"access_token":"mc_jwt","expires_in":86400}
    );
    try std.testing.expectEqualStrings("mc_jwt", mc.access_token);

    try std.testing.expect(try parseEntitlementsHasJava(a, .ok,
        \\{"items":[{"name":"product_minecraft"},{"name":"game_minecraft"}]}
    ));
    try std.testing.expect(try parseEntitlementsHasJava(a, .ok,
        \\{"items":[{"name":"product_game_pass_pc"}]}
    ));
    try std.testing.expect(try parseEntitlementsHasJava(a, .ok,
        \\{"items":[{"name":"product_game_pass_ultimate"}]}
    ));
    try std.testing.expect(!try parseEntitlementsHasJava(a, .ok,
        \\{"items":[]}
    ));

    try std.testing.expectError(Error.MinecraftProfileMissing, parseMinecraftProfileResponse(a, .not_found, "{}"));
    const prof = try parseMinecraftProfileResponse(a, .ok,
        \\{"id":"853c80ef3c3749fdaa49938b674adae6","name":"Steve"}
    );
    try std.testing.expectEqualStrings("Steve", prof.name);
}

test "normalizeAuthServerUrl, parseAuthlibLatestArtifact and parseYggdrasilAuthResponse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqualStrings("https://ely.by", try normalizeAuthServerUrl(a, "ely.by"));
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", try normalizeAuthServerUrl(a, "http://127.0.0.1:8080"));
    try std.testing.expectEqualStrings("http://[::1]:8080/auth", try normalizeAuthServerUrl(a, "http://[::1]:8080/auth"));
    try std.testing.expectError(Error.UnsafeAuthUrl, normalizeAuthServerUrl(a, "http://[::1]evil.com"));
    try std.testing.expectError(Error.UnsafeAuthUrl, normalizeAuthServerUrl(a, "http://example.com"));
    try std.testing.expectError(Error.UnsafeAuthUrl, normalizeAuthServerUrl(a, "file:///etc/passwd"));
    try std.testing.expectError(Error.UnsafeAuthUrl, normalizeAuthServerUrl(a, "ely.by -Xmx1G"));
    try std.testing.expectError(Error.UnsafeAuthUrl, normalizeAuthServerUrl(a, "https://"));
    try std.testing.expectError(Error.UnsafeAuthUrl, normalizeAuthServerUrl(a, "https:///path"));
    try std.testing.expectError(Error.UnsafeAuthUrl, normalizeAuthServerUrl(a, "/path"));

    const art = try parseAuthlibLatestArtifact(a,
        \\{"build_number":56,"version":"1.2.8","download_url":"https://authlib-injector.yushi.moe/artifact/56/authlib-injector-1.2.8.jar","checksums":{"sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}
    );
    try std.testing.expectEqual(@as(u64, 56), art.build_number);
    try std.testing.expectEqualStrings("1.2.8", art.version);

    const yg = try parseYggdrasilAuthResponse(a, .ok,
        \\{"error":null,"accessToken":"yg_at","clientToken":"yg_ct","availableProfiles":[{"id":"11112222333344445555666677778888","name":"PlayerOne"}]}
    );
    try std.testing.expectEqualStrings("yg_at", yg.access_token);
    try std.testing.expectEqualStrings("yg_ct", yg.client_token.?);
    try std.testing.expectEqualStrings("PlayerOne", yg.profile_name);
}

test "device code response accepts null error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parseDeviceCodeResponse(arena.allocator(),
        \\{"error":null,"device_code":"d","user_code":"u","verification_uri":"https://example.test","expires_in":60,"interval":5}
    );
    try std.testing.expectEqualStrings("u", parsed.user_code);
}

test "verifyCachedAuthlib and ensurePrefetchedMetadataB64 offline cache" {
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-authlib-cache";
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};

    const jar = root ++ "/authlib-injector/authlib-injector.jar";
    cwd.createDirPath(io, root ++ "/authlib-injector") catch {};
    try cwd.writeFile(io, .{ .sub_path = jar, .data = "hello" });

    const sha256_hello = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";
    try std.testing.expect(verifyCachedAuthlib(io, "56:" ++ sha256_hello ++ "\n", jar));
    try std.testing.expect(!verifyCachedAuthlib(io, "56:0000000000000000000000000000000000000000000000000000000000000000", jar));
    try std.testing.expect(!verifyCachedAuthlib(io, "malformed-stamp", jar));
    try std.testing.expect(!verifyCachedAuthlib(io, null, jar));

    const api_url = "https://ely.by/api/authlib-injector";
    const cache_path = try prefetchedCachePath(std.testing.allocator, root, api_url);
    defer std.testing.allocator.free(cache_path);
    try cwd.writeFile(io, .{ .sub_path = cache_path, .data = "eyJtZXRhIjp7fX0=\n" });

    const cached = ensurePrefetchedMetadataB64(std.testing.allocator, io, root, api_url, true) orelse
        return error.TestUnexpectedResult;
    defer std.testing.allocator.free(cached);
    try std.testing.expectEqualStrings("eyJtZXRhIjp7fX0=", cached);
}

test "saveAccount and loadAccount round-trip cleanly and validate account names" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const root = ".zig-cache/test-auth-store";
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

    var acc: Account = .{
        .provider = .yggdrasil,
        .username = try a.dupe(u8, "ElyPlayer"),
        .uuid = try a.dupe(u8, "11112222-3333-4444-5555-666677778888"),
        .access_token = try a.dupe(u8, "tok_123"),
        .refresh_token = try a.dupe(u8, "cli_456"),
        .custom_auth_url = try a.dupe(u8, "https://account.ely.by/api/authlib-injector"),
        .client_id = null,
        .expires_at = 0,
    };
    defer acc.deinit(a);

    try saveAccount(a, io, root, "ely_main", acc);

    var loaded = try loadAccount(a, io, root, "ely_main");
    defer loaded.deinit(a);

    try std.testing.expectEqual(AuthProvider.yggdrasil, loaded.provider);
    try std.testing.expectEqualStrings("ElyPlayer", loaded.username);
    try std.testing.expectEqualStrings("tok_123", loaded.access_token);
    try std.testing.expectEqualStrings("cli_456", loaded.refresh_token.?);
    try std.testing.expectEqualStrings("https://account.ely.by/api/authlib-injector", loaded.custom_auth_url.?);

    try saveAccount(a, io, root, "alpha", acc);
    const list = try listAccounts(a, io, root);
    defer {
        for (list) |n| a.free(n);
        a.free(list);
    }
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("alpha", list[0]);
    try std.testing.expectEqualStrings("ely_main", list[1]);

    try deleteAccount(a, io, root, "alpha");
    try std.testing.expectError(error.FileNotFound, loadAccount(a, io, root, "alpha"));

    try std.testing.expectError(mojang.Error.UnsafePath, saveAccount(a, io, root, "../evil", acc));
    try std.testing.expectError(mojang.Error.UnsafePath, loadAccount(a, io, root, "../evil"));
    try std.testing.expectError(mojang.Error.UnsafePath, deleteAccount(a, io, root, "../evil"));
}
