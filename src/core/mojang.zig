const std = @import("std");
const builtin = @import("builtin");
const http = @import("http.zig");

pub const MANIFEST_V2_URL = "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json";

pub const Error = error{
    VersionNotFound,
    Sha1Mismatch,
    InvalidAssetIndex,
    UnsafePath,
    ManifestFetchFailed,
    InvalidVersionMetadata,
    VersionInheritanceCycle,
    VersionInheritanceTooDeep,
    InvalidMavenCoordinate,
};

pub const Latest = struct {
    release: []const u8,
    snapshot: []const u8,
};

pub const VersionEntry = struct {
    id: []const u8,
    type: []const u8,
    url: []const u8,
    sha1: []const u8,
};

pub const VersionManifest = struct {
    latest: Latest,
    versions: []const VersionEntry,

    pub fn findVersion(self: VersionManifest, query: []const u8) ?VersionEntry {
        const target_id = if (std.mem.eql(u8, query, "latest"))
            self.latest.release
        else if (std.mem.eql(u8, query, "snapshot"))
            self.latest.snapshot
        else
            query;

        for (self.versions) |entry| {
            if (std.mem.eql(u8, entry.id, target_id)) {
                return entry;
            }
        }
        return null;
    }
};

pub const DownloadArtifact = struct {
    sha1: ?[]const u8 = null,
    size: ?u64 = null,
    url: []const u8 = "",
    path: ?[]const u8 = null,
};

pub const AssetIndexInfo = struct {
    id: []const u8,
    sha1: []const u8,
    size: u64,
    totalSize: u64 = 0,
    url: []const u8,
};

pub const JavaVersionInfo = struct {
    component: ?[]const u8 = null,
    majorVersion: u32 = 8,
};

pub const LibraryRule = struct {
    action: []const u8,
    os: ?struct {
        name: ?[]const u8 = null,
        arch: ?[]const u8 = null,
        version: ?[]const u8 = null,
    } = null,
    features: ?std.json.Value = null,
};

pub const LibraryDownloads = struct {
    artifact: ?DownloadArtifact = null,
    classifiers: ?std.json.Value = null,
};

pub const Library = struct {
    name: []const u8,
    url: ?[]const u8 = null,
    sha1: ?[]const u8 = null,
    size: ?u64 = null,
    downloads: ?LibraryDownloads = null,
    rules: ?[]const LibraryRule = null,
    natives: ?std.json.Value = null,
    clientreq: ?bool = null,
};

pub const VersionDownloads = struct {
    client: ?DownloadArtifact = null,
    server: ?DownloadArtifact = null,
};

pub const LoggingFile = struct {
    id: []const u8,
    sha1: []const u8,
    size: u64,
    url: []const u8,
};

pub const ClientLogging = struct {
    argument: []const u8,
    file: LoggingFile,
    type: ?[]const u8 = null,
};

pub const VersionLogging = struct {
    client: ?ClientLogging = null,
};

pub const VersionMeta = struct {
    id: []const u8,
    type: ?[]const u8 = null,
    inheritsFrom: ?[]const u8 = null,
    jar: ?[]const u8 = null,
    mainClass: ?[]const u8 = null,
    assetIndex: ?AssetIndexInfo = null,
    downloads: ?VersionDownloads = null,
    javaVersion: ?JavaVersionInfo = null,
    libraries: []const Library = &.{},
    arguments: ?std.json.Value = null,
    minecraftArguments: ?[]const u8 = null,
    logging: ?VersionLogging = null,

    pub fn requiredJavaMajor(self: VersionMeta) u32 {
        return if (self.javaVersion) |jv| jv.majorVersion else 8;
    }
};

test "VersionMeta parses client logging metadata" {
    const json =
        \\{"id":"x","type":"release","mainClass":"Main","assetIndex":{"id":"x","sha1":"0000000000000000000000000000000000000000","size":1,"url":"https://x"},"downloads":{"client":{"sha1":"0000000000000000000000000000000000000000","size":1,"url":"https://x"}},"logging":{"client":{"argument":"-Dlog4j.configurationFile=${path}","file":{"id":"log","sha1":"0000000000000000000000000000000000000000","size":1,"url":"https://x"},"type":"log4j2-xml"}}}
    ;
    const parsed = try std.json.parseFromSlice(VersionMeta, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("log4j2-xml", parsed.value.logging.?.client.?.type.?);
}

test "library rules with features are ignored" {
    const json =
        \\{"name":"example:lib:1","rules":[{"action":"allow","features":{"is_demo_user":true}}]}
    ;
    const parsed = try std.json.parseFromSlice(Library, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expect(!isLibraryAllowed(parsed.value));
}

fn isWindowsReservedName(name: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    const stem = name[0..dot];
    const reserved = [_][]const u8{
        "CON",  "PRN",  "AUX",  "NUL",
        "COM1", "COM2", "COM3", "COM4",
        "COM5", "COM6", "COM7", "COM8",
        "COM9", "LPT1", "LPT2", "LPT3",
        "LPT4", "LPT5", "LPT6", "LPT7",
        "LPT8", "LPT9",
    };
    for (reserved) |r| {
        if (std.ascii.eqlIgnoreCase(stem, r)) return true;
    }
    return false;
}

pub fn isSafeVersionId(id: []const u8) bool {
    if (id.len == 0) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    if (std.mem.indexOfAny(u8, id, "/\\:<>\"|?*") != null) return false;
    for (id) |c| if (std.ascii.isControl(c)) return false;
    if (id[0] == ' ' or id[id.len - 1] == ' ' or id[id.len - 1] == '.') return false;
    if (isWindowsReservedName(id)) return false;
    return true;
}

pub fn isSafeRelativePath(rel: []const u8) bool {
    if (rel.len == 0) return false;
    if (std.mem.indexOfAny(u8, rel, "\x00:<>\"|?*") != null) return false;
    for (rel) |c| if (std.ascii.isControl(c)) return false;
    if (rel[0] == '/' or rel[0] == '\\') return false;
    if (rel.len >= 2 and std.ascii.isAlphabetic(rel[0]) and rel[1] == ':') return false;
    if (std.Io.Dir.path.isAbsolute(rel)) return false;

    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    var has_segment = false;
    while (it.next()) |seg| {
        has_segment = true;
        if (std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return false;
    }
    return has_segment;
}

fn isValidSha1Hex(hex: []const u8) bool {
    if (hex.len != 40) return false;
    for (hex) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

pub fn verifySha1(data: []const u8, expected_hex: []const u8) bool {
    if (!isValidSha1Hex(expected_hex)) return false;
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(data, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    return std.ascii.eqlIgnoreCase(&actual, expected_hex);
}

pub fn fetchManifest(allocator: std.mem.Allocator, io: std.Io) !std.json.Parsed(VersionManifest) {
    const raw = try http.fetchBytes(allocator, io, MANIFEST_V2_URL);
    defer allocator.free(raw);

    return try std.json.parseFromSlice(VersionManifest, allocator, raw, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
}

/// Fetches raw `version_manifest_v2.json`, validates it, caches it under
/// `<root>/versions/version_manifest_v2.json`, and falls back to cache when offline.
pub fn ensureManifestRaw(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
) ![]u8 {
    return ensureManifestRawWithCancel(allocator, io, root_dir, null);
}

pub fn ensureManifestRawWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) ![]u8 {
    const cache_path = try std.fmt.allocPrint(allocator, "{s}/versions/version_manifest_v2.json", .{root_dir});
    defer allocator.free(cache_path);

    var first_err: anyerror = Error.ManifestFetchFailed;
    if (http.fetchBytesWithCancel(allocator, io, MANIFEST_V2_URL, cancel_flag)) |raw| {
        if (std.json.parseFromSlice(VersionManifest, allocator, raw, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        })) |parsed| {
            parsed.deinit();
            http.writeFileAtomic(allocator, io, cache_path, raw) catch {};
            return raw;
        } else |parse_err| {
            first_err = parse_err;
            allocator.free(raw);
        }
    } else |net_err| {
        if (net_err == error.Canceled) return error.Canceled;
        first_err = net_err;
    }

    return std.Io.Dir.cwd().readFileAlloc(
        io,
        cache_path,
        allocator,
        .limited(32 * 1024 * 1024),
    ) catch return first_err;
}

/// Fetches `version_manifest_v2.json`, caches it under `<root>/versions/version_manifest_v2.json`,
/// and falls back to the cached copy when offline.
pub fn ensureManifest(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
) !std.json.Parsed(VersionManifest) {
    return ensureManifestWithCancel(allocator, io, root_dir, null);
}

pub fn ensureManifestWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !std.json.Parsed(VersionManifest) {
    const cache_path = try std.fmt.allocPrint(allocator, "{s}/versions/version_manifest_v2.json", .{root_dir});
    defer allocator.free(cache_path);

    var first_err: anyerror = Error.ManifestFetchFailed;
    if (http.fetchBytesWithCancel(allocator, io, MANIFEST_V2_URL, cancel_flag)) |raw| {
        defer allocator.free(raw);
        if (std.json.parseFromSlice(VersionManifest, allocator, raw, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        })) |parsed| {
            http.writeFileAtomic(allocator, io, cache_path, raw) catch {};
            return parsed;
        } else |parse_err| {
            first_err = parse_err;
        }
    } else |net_err| {
        if (net_err == error.Canceled) return error.Canceled;
        first_err = net_err;
    }

    const cached = std.Io.Dir.cwd().readFileAlloc(
        io,
        cache_path,
        allocator,
        .limited(32 * 1024 * 1024),
    ) catch return first_err;
    defer allocator.free(cached);

    return try std.json.parseFromSlice(VersionManifest, allocator, cached, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
}

/// Reads an already cached `version_manifest_v2.json` without touching the network.
pub fn readCachedManifest(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
) !std.json.Parsed(VersionManifest) {
    const cache_path = try std.fmt.allocPrint(allocator, "{s}/versions/version_manifest_v2.json", .{root_dir});
    defer allocator.free(cache_path);

    const cached = try std.Io.Dir.cwd().readFileAlloc(
        io,
        cache_path,
        allocator,
        .limited(32 * 1024 * 1024),
    );
    defer allocator.free(cached);

    return try std.json.parseFromSlice(VersionManifest, allocator, cached, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
}

pub fn ensureVersionMeta(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    entry: VersionEntry,
) !std.json.Parsed(VersionMeta) {
    return ensureVersionMetaWithCancel(allocator, io, root_dir, entry, null);
}

pub fn ensureVersionMetaWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    entry: VersionEntry,
    cancel_flag: ?*const std.atomic.Value(bool),
) !std.json.Parsed(VersionMeta) {
    if (!isSafeVersionId(entry.id)) return Error.UnsafePath;

    const file_path = try std.fmt.allocPrint(allocator, "{s}/versions/{s}/{s}.json", .{ root_dir, entry.id, entry.id });
    defer allocator.free(file_path);

    if (std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(16 * 1024 * 1024))) |cached| {
        defer allocator.free(cached);
        if (verifySha1(cached, entry.sha1)) {
            return try std.json.parseFromSlice(VersionMeta, allocator, cached, .{
                .allocate = .alloc_always,
                .ignore_unknown_fields = true,
            });
        }
    } else |_| {}

    const raw = try http.fetchBytesWithCancel(allocator, io, entry.url, cancel_flag);
    defer allocator.free(raw);

    if (!verifySha1(raw, entry.sha1)) {
        return Error.Sha1Mismatch;
    }

    try http.writeFileAtomic(allocator, io, file_path, raw);

    return try std.json.parseFromSlice(VersionMeta, allocator, raw, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
}

pub const MavenCoordinate = struct {
    group: []const u8,
    artifact: []const u8,
    version: []const u8,
    classifier: ?[]const u8,
    extension: []const u8,

    pub fn parse(name: []const u8) error{InvalidMavenCoordinate}!MavenCoordinate {
        var extension_parts = std.mem.splitScalar(u8, name, '@');
        var parts = std.mem.splitScalar(u8, extension_parts.first(), ':');
        const coord: MavenCoordinate = .{
            .group = parts.first(),
            .artifact = parts.next() orelse return error.InvalidMavenCoordinate,
            .version = parts.next() orelse return error.InvalidMavenCoordinate,
            .classifier = parts.next(),
            .extension = extension_parts.next() orelse "jar",
        };
        if (parts.next() != null or extension_parts.next() != null) return error.InvalidMavenCoordinate;
        var group_parts = std.mem.splitScalar(u8, coord.group, '.');
        while (group_parts.next()) |part| if (!validMavenPart(part)) return error.InvalidMavenCoordinate;
        for ([_][]const u8{ coord.artifact, coord.version, coord.classifier orelse "jar", coord.extension }) |part| {
            if (!validMavenPart(part)) return error.InvalidMavenCoordinate;
        }
        return coord;
    }

    fn validMavenPart(part: []const u8) bool {
        if (part.len == 0 or part[part.len - 1] == '.') return false;
        for (part) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_.+", c) == null) return false;
        }
        return true;
    }

    pub fn relativePath(self: MavenCoordinate, a: std.mem.Allocator) ![]const u8 {
        const classifier = self.classifier orelse "";
        const path = try std.fmt.allocPrint(a, "{s}/{s}/{s}/{s}-{s}{s}{s}.{s}", .{
            self.group,                               self.artifact, self.version,   self.artifact, self.version,
            if (self.classifier != null) "-" else "", classifier,    self.extension,
        });
        for (path[0..self.group.len]) |*c| if (c.* == '.') {
            c.* = '/';
        };
        return path;
    }

    fn libraryKey(self: MavenCoordinate, a: std.mem.Allocator) ![]const u8 {
        if (self.classifier) |classifier| return std.fmt.allocPrint(a, "{s}:{s}:{s}@{s}", .{ self.group, self.artifact, classifier, self.extension });
        return std.fmt.allocPrint(a, "{s}:{s}@{s}", .{ self.group, self.artifact, self.extension });
    }
};

pub fn mavenUrl(a: std.mem.Allocator, repo: []const u8, rel_path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, repo, "/"), rel_path });
}

fn nonEmptySha1(sha1: ?[]const u8) ?[]const u8 {
    const s = sha1 orelse return null;
    return if (s.len == 0) null else s;
}

pub fn libraryArtifact(a: std.mem.Allocator, lib: Library) !?DownloadArtifact {
    if (lib.downloads) |downloads| {
        var artifact = downloads.artifact orelse return null;
        if (artifact.path == null) artifact.path = try (try MavenCoordinate.parse(lib.name)).relativePath(a);
        if (!isSafeRelativePath(artifact.path.?)) return Error.UnsafePath;
        artifact.sha1 = nonEmptySha1(artifact.sha1) orelse nonEmptySha1(lib.sha1);
        artifact.size = artifact.size orelse lib.size;
        return artifact;
    }
    const rel = try (try MavenCoordinate.parse(lib.name)).relativePath(a);
    const repo = lib.url orelse "https://libraries.minecraft.net";
    const trimmed_repo = std.mem.trimEnd(u8, repo, "/");
    const secure_repo = if (std.mem.eql(u8, trimmed_repo, "http://files.minecraftforge.net/maven") or
        std.mem.eql(u8, trimmed_repo, "https://files.minecraftforge.net/maven"))
        "https://maven.minecraftforge.net"
    else
        repo;
    return .{
        .path = rel,
        .url = if (secure_repo.len == 0) "" else try mavenUrl(a, secure_repo, rel),
        .sha1 = nonEmptySha1(lib.sha1),
        .size = lib.size,
    };
}

pub const ResolvedVersion = struct {
    meta: VersionMeta,
    jar_id: []const u8,
    client: ?DownloadArtifact,
};

/// The caller owns all returned metadata through the supplied arena.
pub fn resolveVersionChain(a: std.mem.Allocator, io: std.Io, root: []const u8, query: []const u8, fetch_missing: bool) !ResolvedVersion {
    return resolveVersionChainWithCancel(a, io, root, query, fetch_missing, null);
}

pub fn resolveVersionChainWithCancel(
    a: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    query: []const u8,
    fetch_missing: bool,
    cancel_flag: ?*const std.atomic.Value(bool),
) !ResolvedVersion {
    var chain: [32]VersionMeta = undefined;
    var len: usize = 0;
    var id = query;
    const cached_manifest = if (fetch_missing) blk: {
        const cached = readCachedManifest(a, io, root) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => break :blk null,
        };
        break :blk cached.value;
    } else null;
    var refreshed_manifest: ?VersionManifest = null;
    while (true) {
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Canceled;
        }
        if (!isSafeVersionId(id)) return Error.UnsafePath;
        if (len == chain.len) return Error.VersionInheritanceTooDeep;
        for (chain[0..len]) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.id, id)) return Error.VersionInheritanceCycle;
        }

        const alias = std.mem.eql(u8, id, "latest") or std.mem.eql(u8, id, "snapshot");
        const meta = blk: {
            if (!(alias and fetch_missing)) {
                if (refreshed_manifest orelse cached_manifest) |cached| {
                    if (cached.findVersion(id)) |entry| {
                        break :blk (try ensureVersionMetaWithCancel(a, io, root, entry, cancel_flag)).value;
                    }
                }
                if (try readLocalVersion(a, io, root, id)) |local| break :blk local;
            }
            if (!fetch_missing) return Error.VersionNotFound;
            if (refreshed_manifest == null) {
                refreshed_manifest = (ensureManifestWithCancel(a, io, root, cancel_flag) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => return err,
                    else => return Error.ManifestFetchFailed,
                }).value;
            }
            const entry = refreshed_manifest.?.findVersion(id) orelse return Error.VersionNotFound;
            id = entry.id;
            break :blk (try ensureVersionMetaWithCancel(a, io, root, entry, cancel_flag)).value;
        };
        if (!std.mem.eql(u8, meta.id, id)) return Error.InvalidVersionMetadata;
        chain[len] = meta;
        len += 1;
        id = meta.inheritsFrom orelse break;
    }

    var merged = chain[len - 1];
    var index = len - 1;
    while (index > 0) {
        index -= 1;
        merged = try mergeVersions(a, merged, chain[index]);
    }
    const jar_id = merged.jar orelse chain[len - 1].id;
    if (!isSafeVersionId(jar_id)) return Error.UnsafePath;
    if (merged.mainClass == null or merged.assetIndex == null) return Error.InvalidVersionMetadata;
    var client: ?DownloadArtifact = null;
    if (std.mem.eql(u8, jar_id, chain[len - 1].id)) {
        if (merged.downloads) |downloads| client = downloads.client;
    } else {
        // An explicit jar may refer to a different installation with its own checksum.
        for (chain[0..len]) |entry| {
            if (!std.mem.eql(u8, jar_id, entry.jar orelse entry.id)) continue;
            if (entry.downloads) |downloads| {
                if (downloads.client != null) {
                    client = downloads.client;
                    break;
                }
            }
        }
        if (client == null) {
            if (try readLocalVersion(a, io, root, jar_id)) |metadata| {
                if (!std.mem.eql(u8, metadata.id, jar_id)) return Error.InvalidVersionMetadata;
                if (metadata.downloads) |downloads| client = downloads.client;
            }
        }
    }
    return .{ .meta = merged, .jar_id = jar_id, .client = client };
}

fn readLocalVersion(a: std.mem.Allocator, io: std.Io, root: []const u8, id: []const u8) !?VersionMeta {
    const path = try std.fmt.allocPrint(a, "{s}/versions/{s}/{s}.json", .{ root, id, id });
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return try std.json.parseFromSliceLeaky(VersionMeta, a, raw, .{ .ignore_unknown_fields = true });
}

fn mergeVersions(a: std.mem.Allocator, parent: VersionMeta, child: VersionMeta) !VersionMeta {
    var merged = child;
    merged.type = child.type orelse parent.type;
    merged.mainClass = child.mainClass orelse parent.mainClass;
    merged.javaVersion = child.javaVersion orelse parent.javaVersion;
    merged.assetIndex = child.assetIndex orelse parent.assetIndex;
    merged.jar = child.jar orelse parent.jar;
    const has_child_game_args = jsonArgs(child.arguments, "game") != null;
    merged.minecraftArguments = child.minecraftArguments orelse if (has_child_game_args) null else parent.minecraftArguments;

    if (parent.downloads) |downloads| {
        merged.downloads = .{
            .client = if (child.downloads) |own| own.client orelse downloads.client else downloads.client,
            .server = if (child.downloads) |own| own.server orelse downloads.server else downloads.server,
        };
    }
    if (merged.logging == null or merged.logging.?.client == null) merged.logging = parent.logging;

    var keys: std.StringHashMapUnmanaged(void) = .empty;
    var libraries: std.ArrayList(Library) = .empty;
    for (child.libraries) |lib| {
        const coord = try MavenCoordinate.parse(lib.name);
        if (isLibraryAllowed(lib)) {
            try keys.put(a, try coord.libraryKey(a), {});
        }
        try libraries.append(a, lib);
    }
    for (parent.libraries) |lib| {
        const coord = try MavenCoordinate.parse(lib.name);
        if (!isLibraryAllowed(lib) or !keys.contains(try coord.libraryKey(a))) {
            try libraries.append(a, lib);
        }
    }
    merged.libraries = libraries.items;

    var arguments: std.json.ObjectMap = .{};
    for ([_][]const u8{ "jvm", "game" }) |key| {
        var list: std.array_list.Managed(std.json.Value) = .init(a);
        const parent_args = if (child.minecraftArguments != null and std.mem.eql(u8, key, "game")) null else jsonArgs(parent.arguments, key);
        const child_args = jsonArgs(child.arguments, key);
        if (parent_args == null and child_args == null) continue;
        if (parent_args) |items| try list.appendSlice(items);
        if (child_args) |items| try list.appendSlice(items);
        try arguments.put(a, key, .{ .array = list });
    }
    if (arguments.count() > 0) merged.arguments = .{ .object = arguments };
    return merged;
}

fn jsonArgs(args: ?std.json.Value, key: []const u8) ?[]const std.json.Value {
    const object = args orelse return null;
    if (object != .object) return null;
    const list = object.object.get(key) orelse return null;
    return if (list == .array) list.array.items else null;
}

fn currentMojangOs() []const u8 {
    return switch (builtin.os.tag) {
        .windows => "windows",
        .linux => "linux",
        .macos => "osx",
        else => "unknown",
    };
}

fn matchesMojangArch(arch: []const u8) bool {
    if (std.mem.eql(u8, arch, "x86")) return builtin.cpu.arch == .x86;
    if (std.mem.eql(u8, arch, "x86_64") or std.mem.eql(u8, arch, "amd64")) return builtin.cpu.arch == .x86_64;
    if (std.mem.eql(u8, arch, "arm64") or std.mem.eql(u8, arch, "aarch64")) return builtin.cpu.arch == .aarch64;
    return false;
}

const win_ver = if (builtin.os.tag == .windows) struct {
    const RTL_OSVERSIONINFOW = extern struct {
        dwOSVersionInfoSize: u32,
        dwMajorVersion: u32,
        dwMinorVersion: u32,
        dwBuildNumber: u32,
        dwPlatformId: u32,
        szCSDVersion: [128]u16,
    };
    extern "ntdll" fn RtlGetVersion(lpVersionInformation: *RTL_OSVERSIONINFOW) callconv(.winapi) i32;
} else struct {};

var host_ver_state: std.atomic.Value(u8) = .init(0);
var host_ver_storage: [64]u8 = undefined;
var host_ver_len: usize = 0;

fn computeHostOsVersion(buf: []u8) usize {
    if (builtin.os.tag == .windows) {
        var info: win_ver.RTL_OSVERSIONINFOW = .{
            .dwOSVersionInfoSize = @sizeOf(win_ver.RTL_OSVERSIONINFOW),
            .dwMajorVersion = 0,
            .dwMinorVersion = 0,
            .dwBuildNumber = 0,
            .dwPlatformId = 0,
            .szCSDVersion = @splat(0),
        };
        if (win_ver.RtlGetVersion(&info) != 0) return 0;
        const ver = std.fmt.bufPrint(buf, "{d}.{d}.{d}", .{
            info.dwMajorVersion,
            info.dwMinorVersion,
            info.dwBuildNumber,
        }) catch return 0;
        return ver.len;
    }
    if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{ .async_limit = .unlimited });
        defer threaded.deinit();
        if (builtin.os.tag == .linux) {
            const raw = std.Io.Dir.cwd().readFileAlloc(
                threaded.io(),
                "/proc/sys/kernel/osrelease",
                std.heap.page_allocator,
                .limited(buf.len),
            ) catch return 0;
            defer std.heap.page_allocator.free(raw);
            const version = std.mem.trim(u8, raw, "\r\n \t");
            if (version.len == 0 or version.len > buf.len) return 0;
            @memcpy(buf[0..version.len], version);
            return version.len;
        } else {
            const raw = std.Io.Dir.cwd().readFileAlloc(
                threaded.io(),
                "/System/Library/CoreServices/SystemVersion.plist",
                std.heap.page_allocator,
                .limited(8192),
            ) catch return 0;
            defer std.heap.page_allocator.free(raw);
            const key_pos = std.mem.indexOf(u8, raw, "<key>ProductVersion</key>") orelse return 0;
            const str_open = std.mem.indexOfPos(u8, raw, key_pos, "<string>") orelse return 0;
            const val_start = str_open + "<string>".len;
            const str_close = std.mem.indexOfPos(u8, raw, val_start, "</string>") orelse return 0;
            const version = std.mem.trim(u8, raw[val_start..str_close], " \t\r\n");
            if (version.len == 0 or version.len > buf.len) return 0;
            @memcpy(buf[0..version.len], version);
            return version.len;
        }
    }
    return 0;
}

fn getHostOsVersion() ?[]const u8 {
    if (host_ver_state.load(.acquire) != 2) {
        if (host_ver_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            host_ver_len = computeHostOsVersion(&host_ver_storage);
            host_ver_state.store(2, .release);
        } else {
            while (host_ver_state.load(.acquire) == 1) {}
        }
    }
    return if (host_ver_len == 0) null else host_ver_storage[0..host_ver_len];
}

fn matchSingleAtom(atom: []const u8, ch: u8) bool {
    if (atom[0] == '\\' and atom.len >= 2) {
        if (atom[1] == 'd') return std.ascii.isDigit(ch);
        return ch == atom[1];
    }
    if (atom[0] == '[' and atom.len >= 2) {
        const cls = atom[1 .. atom.len - 1];
        const negate = cls.len > 0 and cls[0] == '^';
        const spec = if (negate) cls[1..] else cls;
        var matched = false;
        var j: usize = 0;
        while (j < spec.len) {
            if (j + 2 < spec.len and spec[j + 1] == '-') {
                if (ch >= spec[j] and ch <= spec[j + 2]) matched = true;
                j += 3;
            } else {
                if (ch == spec[j]) matched = true;
                j += 1;
            }
        }
        return if (negate) !matched else matched;
    }
    if (atom[0] == '.') return true;
    return ch == atom[0];
}

fn matchGroupStar(inner: []const u8, rest_pat: []const u8, text: []const u8, exact_end: bool) bool {
    var alts = std.mem.splitScalar(u8, inner, '|');
    while (alts.next()) |alt| {
        if (alt.len > 0 and std.mem.startsWith(u8, text, alt)) {
            if (matchGroupStar(inner, rest_pat, text[alt.len..], exact_end)) return true;
        }
    }
    return matchPatternAt(rest_pat, text, exact_end);
}

fn matchPatternAt(pat: []const u8, text: []const u8, exact_end: bool) bool {
    if (pat.len == 0) return if (exact_end) text.len == 0 else true;

    if (pat[0] == '$' and pat.len == 1) return text.len == 0;

    if (pat[0] == '(') {
        if (std.mem.indexOfScalarPos(u8, pat, 1, ')')) |close_idx| {
            const inner = pat[1..close_idx];
            const after_group = pat[close_idx + 1 ..];
            const quant: ?u8 = if (after_group.len > 0 and
                (after_group[0] == '*' or after_group[0] == '+' or after_group[0] == '?'))
                after_group[0]
            else
                null;
            const rest_pat = if (quant != null) after_group[1..] else after_group;

            var alts = std.mem.splitScalar(u8, inner, '|');
            while (alts.next()) |alt| {
                if (std.mem.startsWith(u8, text, alt)) {
                    if (quant == '*' or quant == '+') {
                        if (alt.len > 0 and matchGroupStar(inner, rest_pat, text[alt.len..], exact_end)) {
                            return true;
                        }
                    } else {
                        if (matchPatternAt(rest_pat, text[alt.len..], exact_end)) return true;
                    }
                }
            }
            if (quant == '?' or quant == '*') {
                return matchPatternAt(rest_pat, text, exact_end);
            }
            return false;
        }
    }

    const atom_len: usize = if (pat[0] == '\\' and pat.len >= 2)
        2
    else if (pat[0] == '[') blk: {
        const close_idx = std.mem.indexOfScalarPos(u8, pat, 1, ']') orelse break :blk 1;
        break :blk close_idx + 1;
    } else 1;

    const atom = pat[0..atom_len];
    const after_atom = pat[atom_len..];

    if (after_atom.len > 0 and (after_atom[0] == '*' or after_atom[0] == '+' or after_atom[0] == '?')) {
        const quant = after_atom[0];
        const next_pat = after_atom[1..];
        const min_rep: usize = if (quant == '+') 1 else 0;
        const max_rep: usize = if (quant == '?') 1 else text.len;

        var count: usize = 0;
        while (count < max_rep and count < text.len and matchSingleAtom(atom, text[count])) : (count += 1) {}
        if (count < min_rep) return false;

        var rep: usize = count;
        while (true) {
            if (matchPatternAt(next_pat, text[rep..], exact_end)) return true;
            if (rep == min_rep) break;
            rep -= 1;
        }
        return false;
    }

    if (text.len == 0 or !matchSingleAtom(atom, text[0])) return false;
    return matchPatternAt(after_atom, text[1..], exact_end);
}

/// Evaluates simple Mojang regex version patterns (e.g. "^10\\.", "^(10|11)\\.").
pub fn matchesVersionPattern(pattern: []const u8, actual: []const u8) bool {
    const anchored = pattern.len > 0 and pattern[0] == '^';
    const raw_pat = if (anchored) pattern[1..] else pattern;
    const exact_end = raw_pat.len > 0 and
        raw_pat[raw_pat.len - 1] == '$' and
        (raw_pat.len == 1 or raw_pat[raw_pat.len - 2] != '\\');
    const pat = if (exact_end) raw_pat[0 .. raw_pat.len - 1] else raw_pat;

    if (anchored) return matchPatternAt(pat, actual, exact_end);
    for (0..actual.len + 1) |pos| {
        if (matchPatternAt(pat, actual[pos..], exact_end)) return true;
    }
    return false;
}

pub fn isLibraryAllowed(lib: Library) bool {
    if (lib.clientreq) |req| if (!req) return false;
    const rules = lib.rules orelse return true;
    if (rules.len == 0) return true;

    var allowed = false;
    const os_name = currentMojangOs();
    const host_ver = getHostOsVersion();

    for (rules) |rule| {
        if (rule.features != null) continue;
        var matches = true;
        if (rule.os) |os_cond| {
            if (os_cond.name) |name| {
                if (!std.mem.eql(u8, name, os_name)) matches = false;
            }
            if (os_cond.arch) |arch| {
                if (!matchesMojangArch(arch)) matches = false;
            }
            if (os_cond.version) |ver_pat| {
                if (host_ver) |actual| {
                    if (!matchesVersionPattern(ver_pat, actual)) matches = false;
                } else if (std.mem.eql(u8, ver_pat, "^10\\.5\\.")) {
                    matches = false;
                }
            }
        }
        if (matches) {
            allowed = std.mem.eql(u8, rule.action, "allow");
        }
    }
    return allowed;
}

pub fn isNativeLibraryName(name: []const u8) bool {
    return std.mem.indexOf(u8, name, ":natives-") != null;
}

fn lookupClassifier(cls_obj: std.json.ObjectMap, key: []const u8) ?DownloadArtifact {
    const obj_val = cls_obj.get(key) orelse return null;
    if (obj_val != .object) return null;

    const url_v = obj_val.object.get("url") orelse return null;
    const sha1_v = obj_val.object.get("sha1") orelse return null;
    const size_v = obj_val.object.get("size") orelse return null;
    if (url_v != .string or sha1_v != .string or size_v != .integer or size_v.integer < 0) return null;

    const path_v = obj_val.object.get("path");
    const path_str: ?[]const u8 = if (path_v) |pv| (if (pv == .string) pv.string else null) else null;

    return .{
        .url = url_v.string,
        .sha1 = nonEmptySha1(sha1_v.string),
        .size = @intCast(size_v.integer),
        .path = path_str,
    };
}

pub fn extractNativeArtifact(lib: Library) ?DownloadArtifact {
    const dls = lib.downloads orelse return null;
    const cls_val = dls.classifiers orelse return null;
    if (cls_val != .object) return null;
    const cls_obj = cls_val.object;

    const os_key = currentMojangOs();
    const arch_bits: []const u8 = if (builtin.cpu.arch == .x86) "32" else "64";

    // Legacy native classifier templates may include the architecture placeholder.
    if (lib.natives) |nat_val| {
        if (nat_val == .object) {
            if (nat_val.object.get(os_key)) |tmpl_v| {
                if (tmpl_v == .string) {
                    const tmpl = tmpl_v.string;
                    if (std.mem.indexOf(u8, tmpl, "${arch}")) |pos| {
                        var buf: [64]u8 = undefined;
                        if (pos + 7 <= tmpl.len and tmpl.len - 7 + arch_bits.len <= buf.len) {
                            const key = std.fmt.bufPrint(&buf, "{s}{s}{s}", .{
                                tmpl[0..pos],
                                arch_bits,
                                tmpl[pos + 7 ..],
                            }) catch null;
                            if (key) |k| {
                                if (lookupClassifier(cls_obj, k)) |art| return art;
                            }
                        }
                    } else {
                        if (lookupClassifier(cls_obj, tmpl)) |art| return art;
                    }
                }
            }
        }
    }

    const candidates: []const []const u8 = switch (builtin.os.tag) {
        .windows => if (builtin.cpu.arch == .x86)
            &.{ "natives-windows", "natives-windows-32" }
        else if (builtin.cpu.arch == .aarch64)
            &.{ "natives-windows-arm64", "natives-windows", "natives-windows-64" }
        else
            &.{ "natives-windows", "natives-windows-64" },
        .linux => if (builtin.cpu.arch == .aarch64)
            &.{ "natives-linux-arm64", "natives-linux" }
        else
            &.{ "natives-linux", "natives-linux-64" },
        .macos => if (builtin.cpu.arch == .aarch64)
            &.{ "natives-macos-arm64", "natives-osx-arm64", "natives-osx", "natives-macos" }
        else
            &.{ "natives-osx", "natives-macos" },
        else => return null,
    };

    for (candidates) |key| {
        if (lookupClassifier(cls_obj, key)) |art| return art;
    }
    return null;
}

pub fn isJsonRulesAllowed(rules_val: std.json.Value) bool {
    return isLaunchRuleAllowed(rules_val, false);
}

pub fn isLaunchRuleAllowed(rules_val: std.json.Value, custom_resolution: bool) bool {
    if (rules_val != .array) return true;
    if (rules_val.array.items.len == 0) return true;

    var allowed = false;
    const os_name = currentMojangOs();
    const host_ver = getHostOsVersion();

    for (rules_val.array.items) |rule_val| {
        if (rule_val != .object) continue;
        const action_v = rule_val.object.get("action") orelse continue;
        if (action_v != .string) continue;

        if (rule_val.object.get("features")) |features| {
            if (features != .object) continue;
            var iter = features.object.iterator();
            var matches_features = true;
            while (iter.next()) |feature| {
                const enabled = std.mem.eql(u8, feature.key_ptr.*, "has_custom_resolution") and custom_resolution;
                if (feature.value_ptr.* != .bool or feature.value_ptr.bool != enabled) {
                    matches_features = false;
                    break;
                }
            }
            if (!matches_features) continue;
        }

        var matches = true;
        if (rule_val.object.get("os")) |os_val| {
            if (os_val == .object) {
                if (os_val.object.get("name")) |name_v| {
                    if (name_v == .string and !std.mem.eql(u8, name_v.string, os_name)) {
                        matches = false;
                    }
                }
                if (os_val.object.get("arch")) |arch_v| {
                    if (arch_v == .string and !matchesMojangArch(arch_v.string)) {
                        matches = false;
                    }
                }
                if (os_val.object.get("version")) |ver_v| {
                    if (ver_v == .string) {
                        if (host_ver) |actual| {
                            if (!matchesVersionPattern(ver_v.string, actual)) matches = false;
                        } else if (std.mem.eql(u8, ver_v.string, "^10\\.5\\.")) {
                            matches = false;
                        }
                    }
                }
            }
        }
        if (matches) {
            allowed = std.mem.eql(u8, action_v.string, "allow");
        }
    }
    return allowed;
}

pub const AssetItem = struct {
    /// Logical asset name inside the index (e.g. "sound/ambient/cave.ogg").
    name: []u8,
    hash: []u8,
    size: u64,
};

pub const AssetIndex = struct {
    items: []AssetItem,
    is_virtual: bool = false,
    map_to_resources: bool = false,

    pub fn deinit(self: AssetIndex, allocator: std.mem.Allocator) void {
        for (self.items) |item| {
            allocator.free(item.name);
            allocator.free(item.hash);
        }
        allocator.free(self.items);
    }
};

fn parseAssetIndex(allocator: std.mem.Allocator, raw: []const u8) !AssetIndex {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return Error.InvalidAssetIndex;
    const root = parsed.value.object;

    const objects_val = root.get("objects") orelse return Error.InvalidAssetIndex;
    if (objects_val != .object) return Error.InvalidAssetIndex;

    const is_virtual = if (root.get("virtual")) |v| (v == .bool and v.bool) else false;
    const map_to_resources = if (root.get("map_to_resources")) |v| (v == .bool and v.bool) else false;

    var list: std.ArrayList(AssetItem) = .empty;
    errdefer {
        for (list.items) |item| {
            allocator.free(item.name);
            allocator.free(item.hash);
        }
        list.deinit(allocator);
    }

    var it = objects_val.object.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        const obj = kv.value_ptr.*;
        if (obj != .object) continue;

        const hash_val = obj.object.get("hash") orelse continue;
        const size_val = obj.object.get("size") orelse continue;
        if (hash_val != .string or size_val != .integer or size_val.integer < 0) continue;

        const hash = hash_val.string;
        if (!isValidSha1Hex(hash)) continue;
        if (!isSafeRelativePath(name)) continue;

        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        const hash_copy = try allocator.dupe(u8, hash);
        errdefer allocator.free(hash_copy);

        try list.append(allocator, .{
            .name = name_copy,
            .hash = hash_copy,
            .size = @intCast(size_val.integer),
        });
    }

    return .{
        .items = try list.toOwnedSlice(allocator),
        .is_virtual = is_virtual,
        .map_to_resources = map_to_resources,
    };
}

pub fn ensureAssetIndex(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    info: AssetIndexInfo,
) !AssetIndex {
    return ensureAssetIndexWithCancel(allocator, io, root_dir, info, null);
}

pub fn ensureAssetIndexWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    info: AssetIndexInfo,
    cancel_flag: ?*const std.atomic.Value(bool),
) !AssetIndex {
    if (!isSafeVersionId(info.id)) return Error.UnsafePath;

    const file_path = try std.fmt.allocPrint(allocator, "{s}/assets/indexes/{s}.json", .{ root_dir, info.id });
    defer allocator.free(file_path);

    var raw_opt: ?[]u8 = null;
    if (std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(32 * 1024 * 1024))) |cached| {
        if (verifySha1(cached, info.sha1)) {
            raw_opt = cached;
        } else {
            allocator.free(cached);
        }
    } else |_| {}

    const raw = raw_opt orelse blk: {
        const downloaded = try http.fetchBytesWithCancel(allocator, io, info.url, cancel_flag);
        errdefer allocator.free(downloaded);
        if (!verifySha1(downloaded, info.sha1)) return Error.Sha1Mismatch;

        try http.writeFileAtomic(allocator, io, file_path, downloaded);
        break :blk downloaded;
    };
    defer allocator.free(raw);

    return parseAssetIndex(allocator, raw);
}

/// Reads and parses an already-downloaded asset index from `<root>/assets/indexes`.
pub fn readAssetIndexFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    id: []const u8,
) !AssetIndex {
    if (!isSafeVersionId(id)) return Error.UnsafePath;

    const path = try std.fmt.allocPrint(allocator, "{s}/assets/indexes/{s}.json", .{ root_dir, id });
    defer allocator.free(path);

    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(raw);

    return parseAssetIndex(allocator, raw);
}

/// Copies content-addressed asset objects into a logical layout directory.
///
/// Used for legacy `virtual` indexes (`assets/virtual/legacy`) and for
/// `map_to_resources` indexes (`<instance>/resources`). Files whose size/mtime
/// already match are skipped.
pub fn materializeAssets(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    index: AssetIndex,
    dest_root: []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dest_root);

    for (index.items) |item| {
        if (!isSafeRelativePath(item.name) or !isValidSha1Hex(item.hash)) continue;

        const src = try std.fmt.allocPrint(
            allocator,
            "{s}/assets/objects/{s}/{s}",
            .{ root_dir, item.hash[0..2], item.hash },
        );
        defer allocator.free(src);

        const dst = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dest_root, item.name });
        defer allocator.free(dst);

        if (std.Io.Dir.path.dirname(dst)) |parent_dir| {
            try cwd.createDirPath(io, parent_dir);
        }

        const dst_size_ok = if (cwd.openFile(io, dst, .{ .mode = .read_only })) |f| blk: {
            defer f.close(io);
            break :blk (f.length(io) catch 0) == item.size;
        } else |_| false;
        if (!dst_size_ok) {
            cwd.deleteFile(io, dst) catch {};
        }

        _ = try cwd.updateFile(io, src, cwd, dst, .{});
    }
}

/// Standard Minecraft offline UUID (UUID v3 of "OfflinePlayer:<username>")
pub fn offlineUuid(allocator: std.mem.Allocator, username: []const u8) ![]u8 {
    var hasher = std.crypto.hash.Md5.init(.{});
    hasher.update("OfflinePlayer:");
    hasher.update(username);
    var b: [16]u8 = undefined;
    hasher.final(&b);

    // Version 3 and RFC 4122 variant
    b[6] = (b[6] & 0x0f) | 0x30;
    b[8] = (b[8] & 0x3f) | 0x80;

    const hex = std.fmt.bytesToHex(b, .lower);
    return try std.fmt.allocPrint(allocator, "{s}-{s}-{s}-{s}-{s}", .{
        hex[0..8],
        hex[8..12],
        hex[12..16],
        hex[16..20],
        hex[20..32],
    });
}

test "verifySha1 and manifest parsing" {
    try std.testing.expect(verifySha1("hello", "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d"));
    try std.testing.expect(!verifySha1("hello", "0000000000000000000000000000000000000000"));

    const sample =
        \\{
        \\  "latest": { "release": "1.21.11", "snapshot": "26.1-rc1" },
        \\  "versions": [
        \\    { "id": "1.21.11", "type": "release", "url": "https://example.com/1.21.11.json", "sha1": "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d" }
        \\  ]
        \\}
    ;
    const parsed = try std.json.parseFromSlice(VersionManifest, std.testing.allocator, sample, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    const found = parsed.value.findVersion("latest") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("1.21.11", found.id);
}

test "parseAssetIndex keeps logical names and legacy flags" {
    const sample =
        \\{
        \\  "objects": {
        \\    "sound/a.ogg": { "hash": "aa00000000000000000000000000000000000000", "size": 10 },
        \\    "sound/b.ogg": { "hash": "aa00000000000000000000000000000000000000", "size": 10 },
        \\    "lang/en_us.lang": { "hash": "bb00000000000000000000000000000000000000", "size": 20 },
        \\    "../evil.txt": { "hash": "cc00000000000000000000000000000000000000", "size": 5 }
        \\  },
        \\  "virtual": true,
        \\  "map_to_resources": true
        \\}
    ;

    const idx = try parseAssetIndex(std.testing.allocator, sample);
    defer idx.deinit(std.testing.allocator);

    try std.testing.expect(idx.is_virtual);
    try std.testing.expect(idx.map_to_resources);
    try std.testing.expectEqual(@as(usize, 3), idx.items.len);
}

test "materializeAssets creates nested directories" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const cwd = std.Io.Dir.cwd();

    const root = ".zig-cache/test-materialize";
    const dest = ".zig-cache/test-materialize/virtual";
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};

    const hash = "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d";
    const obj_dir = try std.fmt.allocPrint(a, "{s}/assets/objects/{s}", .{ root, hash[0..2] });
    defer a.free(obj_dir);
    try cwd.createDirPath(io, obj_dir);

    const obj_file = try std.fmt.allocPrint(a, "{s}/{s}", .{ obj_dir, hash });
    defer a.free(obj_file);
    try cwd.writeFile(io, .{ .sub_path = obj_file, .data = "hello" });

    var items = [_]AssetItem{.{
        .name = @constCast("sound/ambient/cave.ogg"),
        .hash = @constCast(hash),
        .size = 5,
    }};
    const index: AssetIndex = .{ .items = &items, .is_virtual = true };

    try materializeAssets(a, io, root, index, dest);

    const out_path = try std.fmt.allocPrint(a, "{s}/sound/ambient/cave.ogg", .{dest});
    defer a.free(out_path);
    const data = try cwd.readFileAlloc(io, out_path, a, .limited(64));
    defer a.free(data);
    try std.testing.expectEqualStrings("hello", data);
}

test "path and version id validation rejects traversal and bad characters" {
    try std.testing.expect(isSafeVersionId("1.21.11"));
    try std.testing.expect(isSafeVersionId("26.1-rc1"));
    try std.testing.expect(!isSafeVersionId(".."));
    try std.testing.expect(!isSafeVersionId("../1.21"));
    try std.testing.expect(!isSafeVersionId("a\\b"));
    try std.testing.expect(!isSafeVersionId("1.21."));
    try std.testing.expect(!isSafeVersionId("1.21 "));
    try std.testing.expect(!isSafeVersionId("ver*"));
    try std.testing.expect(!isSafeVersionId(""));

    try std.testing.expect(isSafeRelativePath("sound/ambient/cave.ogg"));
    try std.testing.expect(!isSafeRelativePath("../secret"));
    try std.testing.expect(!isSafeRelativePath("a/../../b"));
    try std.testing.expect(!isSafeRelativePath("/etc/passwd"));
    try std.testing.expect(!isSafeRelativePath("C:\\Windows\\win.ini"));
    try std.testing.expect(!isSafeRelativePath("file.txt:stream"));
}

test "matchesVersionPattern handles Mojang os.version rules and character classes" {
    try std.testing.expect(matchesVersionPattern("^10\\.", "10.0.22631"));
    try std.testing.expect(matchesVersionPattern("^(10|11)\\.", "10.0.22631"));
    try std.testing.expect(matchesVersionPattern("^(10|11)\\.", "11.0.1"));
    try std.testing.expect(!matchesVersionPattern("^(10|11)\\.", "12.0.1"));
    try std.testing.expect(!matchesVersionPattern("^10\\.", "6.1.7601"));
    try std.testing.expect(!matchesVersionPattern("^10\\.5\\.", "15.1.0"));
    try std.testing.expect(matchesVersionPattern("^10\\.5\\.", "10.5.8"));
    try std.testing.expect(matchesVersionPattern("^10\\.5\\.[0-9]+", "10.5.8"));
    try std.testing.expect(!matchesVersionPattern("^10\\.5\\.[0-9]+", "10.5.x"));
    try std.testing.expect(matchesVersionPattern("^10\\.5\\.[^0-5]", "10.5.8"));
    try std.testing.expect(!matchesVersionPattern("^10\\.5\\.[^0-5]", "10.5.3"));
    try std.testing.expect(matchesVersionPattern("^10\\.5\\.[0-9]+$", "10.5.8"));
    try std.testing.expect(!matchesVersionPattern("^10\\.5\\.[0-9]+$", "10.5.8abc"));
    try std.testing.expect(matchesVersionPattern("^10\\.[0-9]+0$", "10.120"));
    try std.testing.expect(matchesVersionPattern("^(10|11)?\\.0$", ".0"));
}

test "offlineUuid generates valid deterministic UUID v3" {
    const uuid1 = try offlineUuid(std.testing.allocator, "Steve");
    defer std.testing.allocator.free(uuid1);
    const uuid2 = try offlineUuid(std.testing.allocator, "Steve");
    defer std.testing.allocator.free(uuid2);

    try std.testing.expectEqual(@as(usize, 36), uuid1.len);
    try std.testing.expectEqualStrings(uuid1, uuid2);
    try std.testing.expectEqual(@as(u8, '3'), uuid1[14]);
}

test "Maven coordinates produce repository paths and reject malformed components" {
    const a = std.testing.allocator;
    const coord = try MavenCoordinate.parse("org.example:widget:1.2.3:mappings@tsrg.lzma");
    const path = try coord.relativePath(a);
    defer a.free(path);
    try std.testing.expectEqualStrings("org/example/widget/1.2.3/widget-1.2.3-mappings.tsrg.lzma", path);
    const url = try mavenUrl(a, "https://repo.example/", path);
    defer a.free(url);
    try std.testing.expectEqualStrings("https://repo.example/org/example/widget/1.2.3/widget-1.2.3-mappings.tsrg.lzma", url);
    const plain = try (try MavenCoordinate.parse("org.example:widget:1")).relativePath(a);
    defer a.free(plain);
    try std.testing.expectEqualStrings("org/example/widget/1/widget-1.jar", plain);
    for ([_][]const u8{ "a..b:widget:1", "a:widget:../1", "a:widget:1:", "a:widget:1@/jar", "a:widget:", "a:widget:1:x:y" }) |bad| {
        try std.testing.expectError(error.InvalidMavenCoordinate, MavenCoordinate.parse(bad));
    }
}

test "resolveVersionChain inherits launch metadata, merges arguments and replaces versions by Maven identity" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "versions/base");
    try tmp.dir.createDirPath(io, "versions/middle");
    try tmp.dir.createDirPath(io, "versions/child");
    try tmp.dir.writeFile(io, .{ .sub_path = "versions/base/base.json", .data =
        \\{"id":"base","type":"release","mainClass":"Vanilla","javaVersion":{"majorVersion":21},
        \\ "assetIndex":{"id":"assets","sha1":"hash","size":1,"url":"assets-url"},
        \\ "downloads":{"client":{"url":"client-url","size":2}},
        \\ "libraries":[{"name":"a:b:1"},{"name":"a:b:1:extra"},{"name":"other:dep:7"}],
        \\ "arguments":{"jvm":["base-jvm"],"game":["base-game"]}}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "versions/middle/middle.json", .data =
        \\{"id":"middle","inheritsFrom":"base","mainClass":"Loader","arguments":{"jvm":["middle-jvm"]},
        \\ "libraries":[{"name":"a:b:2"},{"name":"a:b:2:extra"}]}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "versions/child/child.json", .data =
        \\{"id":"child","inheritsFrom":"middle","minecraftArguments":"--legacy child",
        \\ "arguments":{"jvm":["child-jvm"],"game":["child-game"]},"libraries":[{"name":"a:b:3"}]}
    });
    const resolved = try resolveVersionChain(a, io, root, "child", false);
    try std.testing.expectEqualStrings("base", resolved.jar_id);
    try std.testing.expectEqualStrings("client-url", resolved.client.?.url);
    try std.testing.expectEqualStrings("Loader", resolved.meta.mainClass.?);
    try std.testing.expectEqualStrings("assets", resolved.meta.assetIndex.?.id);
    try std.testing.expectEqual(@as(u32, 21), resolved.meta.requiredJavaMajor());
    try std.testing.expectEqualStrings("--legacy child", resolved.meta.minecraftArguments.?);
    const game_args = jsonArgs(resolved.meta.arguments, "game").?;
    try std.testing.expectEqual(@as(usize, 1), game_args.len);
    try std.testing.expectEqualStrings("child-game", game_args[0].string);
    const jvm_args = jsonArgs(resolved.meta.arguments, "jvm").?;
    try std.testing.expectEqual(@as(usize, 3), jvm_args.len);
    try std.testing.expectEqualStrings("base-jvm", jvm_args[0].string);
    try std.testing.expectEqualStrings("child-jvm", jvm_args[2].string);
    try std.testing.expectEqualStrings("a:b:3", resolved.meta.libraries[0].name);
    try std.testing.expectEqualStrings("a:b:2:extra", resolved.meta.libraries[1].name);
    try std.testing.expectEqualStrings("other:dep:7", resolved.meta.libraries[2].name);

    try tmp.dir.writeFile(io, .{ .sub_path = "versions/middle/middle.json", .data =
        \\{"id":"middle","inheritsFrom":"child"}
    });
    try std.testing.expectError(error.VersionInheritanceCycle, resolveVersionChain(a, io, root, "child", false));
}

test "isSafeVersionId rejects Windows reserved names and mergeVersions ignores disallowed child overrides" {
    try std.testing.expect(!isSafeVersionId("CON"));
    try std.testing.expect(!isSafeVersionId("nul.txt"));
    try std.testing.expect(!isSafeVersionId("com1"));

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parent = try std.json.parseFromSliceLeaky(VersionMeta, a,
        \\{"id":"base","mainClass":"Main","assetIndex":{"id":"x","sha1":"0000000000000000000000000000000000000000","size":1,"url":"u"},"libraries":[{"name":"org.example:lib:1.0"}]}
    , .{});
    const child = try std.json.parseFromSliceLeaky(VersionMeta, a,
        \\{"id":"child","inheritsFrom":"base","libraries":[{"name":"org.example:lib:2.0","rules":[{"action":"allow","os":{"name":"nonexistent-os"}}]},{"name":"org.example:srv:1.0","clientreq":false}]}
    , .{});
    const merged = try mergeVersions(a, parent, child);
    var allowed_lib_count: usize = 0;
    var saw_parent_lib = false;
    for (merged.libraries) |lib| {
        if (isLibraryAllowed(lib)) {
            allowed_lib_count += 1;
            if (std.mem.eql(u8, lib.name, "org.example:lib:1.0")) saw_parent_lib = true;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), allowed_lib_count);
    try std.testing.expect(saw_parent_lib);
}
