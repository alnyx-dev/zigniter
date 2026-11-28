const http = @import("../http.zig");
const std = @import("std");
const mojang = @import("../mojang.zig");
const modloaders = @import("../modloaders.zig");

const MetaEntry = struct {
    loader: struct { version: []const u8, stable: ?bool = null },
};

fn baseUrl(kind: modloaders.Kind) []const u8 {
    return switch (kind) {
        .fabric => "https://meta.fabricmc.net/v2",
        .quilt => "https://meta.quiltmc.org/v3",
        else => unreachable,
    };
}

/// List and profile functions allocate through the caller's arena.
pub fn list(a: std.mem.Allocator, io: std.Io, kind: modloaders.Kind, game_version: []const u8) ![]const modloaders.Version {
    return listWithCancel(a, io, kind, game_version, null);
}

pub fn listWithCancel(
    a: std.mem.Allocator,
    io: std.Io,
    kind: modloaders.Kind,
    game_version: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) ![]const modloaders.Version {
    if (kind == .quilt) {
        const Game = struct { version: []const u8 };
        const raw = try http.fetchBytesWithCancel(a, io, "https://meta.quiltmc.org/v3/versions/game", cancel_flag);
        const games = try std.json.parseFromSliceLeaky([]const Game, a, raw, .{ .ignore_unknown_fields = true });
        for (games) |game| {
            if (std.mem.eql(u8, game.version, game_version)) break;
        } else return error.UnsupportedGameVersion;
    }

    const encoded_game = try modloaders.encodeSegment(a, game_version);
    const url = try std.fmt.allocPrint(a, "{s}/versions/loader/{s}", .{ baseUrl(kind), encoded_game });
    const raw = try http.fetchBytesWithCancel(a, io, url, cancel_flag);
    return parseVersions(a, raw);
}

fn parseVersions(a: std.mem.Allocator, raw: []const u8) ![]const modloaders.Version {
    const entries = try std.json.parseFromSliceLeaky([]const MetaEntry, a, raw, .{ .ignore_unknown_fields = true });
    const versions = try a.alloc(modloaders.Version, entries.len);
    for (entries, versions) |entry, *version| {
        version.* = .{
            .version = entry.loader.version,
            .stable = entry.loader.stable orelse (std.mem.indexOfScalar(u8, entry.loader.version, '-') == null),
        };
    }
    std.mem.sort(modloaders.Version, versions, {}, modloaders.preferNewest);
    return versions;
}

const quilt_prefix = "quilt-loader-";

pub fn writeProfile(a: std.mem.Allocator, io: std.Io, root: []const u8, kind: modloaders.Kind, game_version: []const u8, requested: ?[]const u8) !modloaders.Installed {
    return writeProfileWithCancel(a, io, root, kind, game_version, requested, null);
}

pub fn writeProfileWithCancel(
    a: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    kind: modloaders.Kind,
    game_version: []const u8,
    requested: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !modloaders.Installed {
    if (kind == .quilt) {
        if (requested) |version| {
            const id = try std.fmt.allocPrint(a, quilt_prefix ++ "{s}-{s}", .{ version, game_version });
            if (try readCachedQuilt(a, io, root, id, game_version)) |installed| return installed;
        }
    }

    const online = fetchProfile(a, io, kind, game_version, requested, cancel_flag) catch |err| {
        if (err == error.Canceled) return err;
        if (kind == .quilt and requested == null and http.isRetryableFetchError(err)) {
            if (try latestCachedQuilt(a, io, root, game_version)) |installed| return installed;
        }
        return err;
    };
    try modloaders.saveProfile(a, io, root, online.installed.id, online.raw);
    return online.installed;
}

fn fetchProfile(
    a: std.mem.Allocator,
    io: std.Io,
    kind: modloaders.Kind,
    game_version: []const u8,
    requested: ?[]const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !struct { installed: modloaders.Installed, raw: []const u8 } {
    const versions = try listWithCancel(a, io, kind, game_version, cancel_flag);
    const version = requested orelse if (versions.len != 0) versions[0].version else return error.LoaderVersionNotFound;
    for (versions) |candidate| {
        if (std.mem.eql(u8, candidate.version, version)) break;
    } else return error.LoaderVersionNotFound;

    const encoded_game = try modloaders.encodeSegment(a, game_version);
    const encoded_loader = try modloaders.encodeSegment(a, version);
    const url = try std.fmt.allocPrint(a, "{s}/versions/loader/{s}/{s}/profile/json", .{ baseUrl(kind), encoded_game, encoded_loader });
    const raw = try http.fetchBytesWithCancel(a, io, url, cancel_flag);
    const profile = try std.json.parseFromSliceLeaky(mojang.VersionMeta, a, raw, .{ .ignore_unknown_fields = true });
    try modloaders.validateProfile(profile, game_version);
    return .{ .installed = .{ .id = profile.id, .loader_version = version }, .raw = raw };
}

fn quiltVersionFromId(id: []const u8, game_version: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, id, quilt_prefix) or !std.mem.endsWith(u8, id, game_version)) return null;
    const suffix = id.len - game_version.len;
    if (suffix <= quilt_prefix.len + 1 or id[suffix - 1] != '-') return null;
    return id[quilt_prefix.len .. suffix - 1];
}

fn readCachedQuilt(a: std.mem.Allocator, io: std.Io, root: []const u8, id: []const u8, game_version: []const u8) !?modloaders.Installed {
    if (!mojang.isSafeVersionId(id) or quiltVersionFromId(id, game_version) == null) return null;
    const path = try std.fmt.allocPrint(a, "{s}/versions/{s}/{s}.json", .{ root, id, id });
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong, error.IsDir => return null,
        else => return err,
    };
    const profile = std.json.parseFromSliceLeaky(mojang.VersionMeta, a, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    if (!std.mem.eql(u8, profile.id, id)) return null;
    modloaders.validateProfile(profile, game_version) catch return null;
    return .{ .id = profile.id, .loader_version = quiltVersionFromId(profile.id, game_version).? };
}

fn latestCachedQuilt(a: std.mem.Allocator, io: std.Io, root: []const u8, game_version: []const u8) !?modloaders.Installed {
    const path = try std.fmt.allocPrint(a, "{s}/versions", .{root});
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io);

    var best: ?modloaders.Installed = null;
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const version = quiltVersionFromId(entry.name, game_version) orelse continue;
        if (best) |previous| {
            const candidate: modloaders.Version = .{ .version = version, .stable = std.mem.indexOfScalar(u8, version, '-') == null };
            const incumbent: modloaders.Version = .{
                .version = previous.loader_version,
                .stable = std.mem.indexOfScalar(u8, previous.loader_version, '-') == null,
            };
            if (!modloaders.preferNewest({}, candidate, incumbent)) continue;
        }
        best = (try readCachedQuilt(a, io, root, entry.name, game_version)) orelse continue;
    }
    return best;
}

test "Meta versions infer Quilt prereleases and prefer newest stable loader" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const versions = try parseVersions(a,
        \\[{"loader":{"version":"0.8.12-beta.2"}},{"loader":{"version":"0.8.9"}},
        \\ {"loader":{"version":"0.8.11","stable":true}},{"loader":{"version":"0.9.0","stable":false}}]
    );
    try std.testing.expectEqualStrings("0.8.11", versions[0].version);
    try std.testing.expectEqualStrings("0.8.9", versions[1].version);
    try std.testing.expect(!versions[2].stable);
    const segment = try modloaders.encodeSegment(a, "26.3 pre+1");
    try std.testing.expectEqualStrings("26.3%20pre%2B1", segment);
}

test "cached Quilt selection rejects mismatches and prefers a valid stable profile" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const entries = [_]struct { id: []const u8, raw: []const u8 }{
        .{ .id = "quilt-loader-0.30.2-1.21.11", .raw = "{\"id\":\"quilt-loader-0.30.2-1.21.11\",\"inheritsFrom\":\"1.21.11\",\"mainClass\":\"Quilt\"}" },
        .{ .id = "quilt-loader-0.31.0-beta.1-1.21.11", .raw = "{\"id\":\"quilt-loader-0.31.0-beta.1-1.21.11\",\"inheritsFrom\":\"1.21.11\",\"mainClass\":\"Quilt\"}" },
        .{ .id = "quilt-loader-0.32.0-1.21.11", .raw = "{\"id\":\"wrong\",\"inheritsFrom\":\"1.21.11\",\"mainClass\":\"Quilt\"}" },
        .{ .id = "quilt-loader-0.33.0-1.21.11", .raw = "{\"id\":\"quilt-loader-0.33.0-1.21.11\",\"inheritsFrom\":\"26.3\",\"mainClass\":\"Quilt\"}" },
        .{ .id = "quilt-loader-0.34.0-1.21.11", .raw = "{" },
    };
    for (entries) |entry| try modloaders.saveProfile(a, io, root, entry.id, entry.raw);

    const pinned = try writeProfile(a, io, root, .quilt, "1.21.11", "0.31.0-beta.1");
    try std.testing.expectEqualStrings(entries[1].id, pinned.id);
    try std.testing.expectEqualStrings("0.31.0-beta.1", pinned.loader_version);
    const best = (try latestCachedQuilt(a, io, root, "1.21.11")).?;
    try std.testing.expectEqualStrings(entries[0].id, best.id);
    try std.testing.expectEqualStrings("0.30.2", best.loader_version);
    try std.testing.expect((try latestCachedQuilt(a, io, root, "26.3")) == null);
}
