const std = @import("std");
const engine_mod = @import("engine.zig");
const mojang = @import("mojang.zig");
const downloader = @import("downloader.zig");
const modloaders = @import("modloaders.zig");
const instances = @import("instance.zig");
const pack = @import("pack.zig");

pub const Error = error{
    InvalidMrpack,
    UnsupportedMrpackFormat,
    MrpackMissingMinecraft,
    MrpackMultipleLoaders,
};

pub const ImportOptions = struct {
    mrpack_path: []const u8,
    instance_name: ?[]const u8 = null,
    include_optional: bool = true,
    ram_mb: ?u32 = null,
    account_name: ?[]const u8 = null,
    overwrite: bool = false,
};

pub const ImportResult = struct {
    instance_name: []u8,
    version_id: []u8,
    minecraft_version: []u8,
    loader_kind: ?modloaders.Kind,
    loader_version: ?[]u8,
    files_downloaded: usize,
    files_skipped: usize,
    overrides_copied: usize,

    pub fn deinit(self: ImportResult, a: std.mem.Allocator) void {
        a.free(self.instance_name);
        a.free(self.version_id);
        a.free(self.minecraft_version);
        if (self.loader_version) |lv| a.free(lv);
    }
};

const IndexEnv = struct {
    client: ?[]const u8 = null,
    server: ?[]const u8 = null,
};

const IndexHashes = struct {
    sha1: ?[]const u8 = null,
    sha512: ?[]const u8 = null,
};

const IndexFile = struct {
    path: []const u8,
    hashes: IndexHashes = .{},
    env: ?IndexEnv = null,
    downloads: []const []const u8 = &.{},
    fileSize: ?u64 = null,
};

pub const Index = struct {
    formatVersion: u32,
    game: []const u8,
    versionId: []const u8 = "",
    name: []const u8,
    summary: ?[]const u8 = null,
    files: []const IndexFile = &.{},
    dependencies: std.json.ArrayHashMap([]const u8) = .{},
};

const LoaderSpec = pack.LoaderSpec;

fn parseIndex(a: std.mem.Allocator, raw: []const u8) !Index {
    const idx = std.json.parseFromSliceLeaky(Index, a, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return Error.InvalidMrpack,
    };
    if (idx.formatVersion != 1) return Error.UnsupportedMrpackFormat;
    if (!std.mem.eql(u8, idx.game, "minecraft")) return Error.UnsupportedMrpackFormat;
    if (idx.name.len == 0) return Error.InvalidMrpack;
    return idx;
}

fn resolveDependencies(idx: Index) !struct { mc_version: []const u8, loader: ?LoaderSpec } {
    const mc_ver = idx.dependencies.map.get("minecraft") orelse return Error.MrpackMissingMinecraft;
    if (!mojang.isSafeVersionId(mc_ver)) return mojang.Error.UnsafePath;

    var found_loader: ?LoaderSpec = null;
    const mappings = [_]struct { key: []const u8, kind: modloaders.Kind }{
        .{ .key = "fabric-loader", .kind = .fabric },
        .{ .key = "quilt-loader", .kind = .quilt },
        .{ .key = "forge", .kind = .forge },
        .{ .key = "neoforge", .kind = .neoforge },
    };

    for (mappings) |m| {
        if (idx.dependencies.map.get(m.key)) |ver| {
            if (ver.len == 0) return Error.InvalidMrpack;
            if (found_loader != null) return Error.MrpackMultipleLoaders;
            found_loader = .{ .kind = m.kind, .version = ver };
        }
    }

    return .{ .mc_version = mc_ver, .loader = found_loader };
}

pub const sanitizeInstanceName = pack.sanitizeInstanceName;

fn isLoopbackHttpUrl(url: []const u8) bool {
    if (!std.mem.startsWith(u8, url, "http://")) return false;
    const rest = url["http://".len..];
    if (std.mem.startsWith(u8, rest, "[::1]")) {
        const after = rest["[::1]".len..];
        return after.len == 0 or after[0] == ':' or after[0] == '/' or after[0] == '?' or after[0] == '#';
    }
    const end = std.mem.indexOfAny(u8, rest, ":/?#") orelse rest.len;
    const host = rest[0..end];
    return std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "127.0.0.1");
}

fn pickDownloadUrl(downloads: []const []const u8) ?[]const u8 {
    for (downloads) |url| {
        if (std.ascii.startsWithIgnoreCase(url, "https://") or isLoopbackHttpUrl(url)) {
            return url;
        }
    }
    return null;
}

fn shouldIncludeFile(file: IndexFile, include_optional: bool) !bool {
    const env = file.env orelse return true;
    const client = env.client orelse return true;
    if (std.mem.eql(u8, client, "required")) return true;
    if (std.mem.eql(u8, client, "optional")) return include_optional;
    if (std.mem.eql(u8, client, "unsupported")) return false;
    return Error.InvalidMrpack;
}

pub fn importModpack(eng: *engine_mod.Engine, opts: ImportOptions) !ImportResult {
    eng.resetCancel();
    if (eng.isCancelled()) return error.Canceled;

    const io = eng.io();
    var arena: std.heap.ArenaAllocator = .init(eng.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    eng.emitStage("Reading modpack manifest");
    const index_raw = try pack.readManifest(a, io, opts.mrpack_path, "modrinth.index.json", Error.InvalidMrpack);
    const idx = try parseIndex(a, index_raw);
    const deps = try resolveDependencies(idx);

    const instance_name = if (opts.instance_name) |explicit| blk: {
        if (!mojang.isSafeVersionId(explicit)) return mojang.Error.UnsafePath;
        break :blk explicit;
    } else try sanitizeInstanceName(a, idx.name);

    if (opts.account_name) |acc| {
        if (!mojang.isSafeVersionId(acc)) return mojang.Error.UnsafePath;
    }

    const inst_dir = try instances.directory(a, eng.root_dir, instance_name);
    const lock = try eng.acquireRootLock();
    defer lock.close(io);
    try pack.checkInstanceDirectory(io, eng.root_dir, instance_name);
    try pack.checkInstance(a, io, inst_dir, opts.overwrite);

    var tasks: std.ArrayList(downloader.Task) = .empty;
    var files: pack.Files = .{};

    for (idx.files) |file| {
        if (!try shouldIncludeFile(file, opts.include_optional)) continue;
        const path = try pack.normalizePath(a, file.path);

        const url = pickDownloadUrl(file.downloads) orelse return Error.InvalidMrpack;
        const sha1 = file.hashes.sha1;
        const sha512 = file.hashes.sha512;
        if (sha1 == null and sha512 == null) return Error.InvalidMrpack;

        const key = try pack.pathKey(a, path);
        if (files.contains(key)) continue;
        try pack.checkInstanceFile(io, inst_dir, path);
        try files.put(a, key, .{ .path = path, .origin = .download, .url = url });
        const dest = try std.fmt.allocPrint(a, "{s}/{s}", .{ inst_dir, path });

        try tasks.append(a, .{
            .url = url,
            .dest_path = dest,
            .sha1 = sha1,
            .sha512 = sha512,
            .size = file.fileSize,
        });
    }

    const profile = try pack.prepare(a, eng, deps.mc_version, deps.loader);
    const dl_stats = try pack.download(eng, tasks.items);
    const overrides_copied = try pack.finalize(a, eng, opts.mrpack_path, inst_dir, &.{ "overrides", "client-overrides" }, &files, .{
        .name = instance_name,
        .version_id = profile.version_id,
        .modloader = profile.loader,
        .ram_mb = opts.ram_mb,
        .account_name = opts.account_name,
        .pack = .{
            .provider = .modrinth,
            .name = idx.name,
            .version = idx.versionId,
            .minecraft_version = deps.mc_version,
            .files = &.{},
        },
    });

    const out_name = try eng.allocator.dupe(u8, instance_name);
    errdefer eng.allocator.free(out_name);
    const out_ver = try eng.allocator.dupe(u8, profile.version_id);
    errdefer eng.allocator.free(out_ver);
    const out_mc = try eng.allocator.dupe(u8, deps.mc_version);
    errdefer eng.allocator.free(out_mc);
    const out_loader_ver: ?[]u8 = if (profile.loader) |loader| try eng.allocator.dupe(u8, loader.version) else null;

    return .{
        .instance_name = out_name,
        .version_id = out_ver,
        .minecraft_version = out_mc,
        .loader_kind = if (profile.loader) |loader| loader.type else null,
        .loader_version = out_loader_ver,
        .files_downloaded = dl_stats.downloaded,
        .files_skipped = dl_stats.skipped,
        .overrides_copied = overrides_copied,
    };
}

const pack_test = @import("pack_test.zig");
const buildStoreZip = pack_test.buildStoreZip;

test "mrpack parses dependencies, filters client env and sanitizes instance names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const idx = try parseIndex(a,
        \\{
        \\  "formatVersion": 1,
        \\  "game": "minecraft",
        \\  "versionId": "1.0.0",
        \\  "name": "Cool Pack: v1!",
        \\  "files": [
        \\    {"path": "mods/req.jar", "env": {"client": "required"}, "hashes": {"sha1": "0000000000000000000000000000000000000000"}, "downloads": ["https://cdn.modrinth.com/req.jar"]},
        \\    {"path": "mods/opt.jar", "env": {"client": "optional"}, "hashes": {"sha1": "0000000000000000000000000000000000000000"}, "downloads": ["https://cdn.modrinth.com/opt.jar"]},
        \\    {"path": "mods/srv.jar", "env": {"client": "unsupported", "server": "required"}, "hashes": {"sha1": "0000000000000000000000000000000000000000"}, "downloads": ["https://cdn.modrinth.com/srv.jar"]}
        \\  ],
        \\  "dependencies": {
        \\    "minecraft": "1.21.1",
        \\    "fabric-loader": "0.16.5"
        \\  }
        \\}
    );
    const deps = try resolveDependencies(idx);
    try std.testing.expectEqualStrings("1.21.1", deps.mc_version);
    try std.testing.expectEqual(modloaders.Kind.fabric, deps.loader.?.kind);
    try std.testing.expectEqualStrings("0.16.5", deps.loader.?.version);

    try std.testing.expect(try shouldIncludeFile(idx.files[0], false));
    try std.testing.expect(!try shouldIncludeFile(idx.files[1], false));
    try std.testing.expect(try shouldIncludeFile(idx.files[1], true));
    try std.testing.expect(!try shouldIncludeFile(idx.files[2], true));

    const safe = try sanitizeInstanceName(a, idx.name);
    try std.testing.expectEqualStrings("Cool Pack- v1!", safe);

    try std.testing.expectError(Error.UnsupportedMrpackFormat, parseIndex(a,
        \\{"formatVersion": 2, "game": "minecraft", "name": "New"}
    ));
}

test "extractOverrides applies client-overrides over overrides and rejects zip slip" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const zip_bytes = try buildStoreZip(a, &.{
        .{ .name = "modrinth.index.json", .data = "{}" },
        .{ .name = "overrides/config/settings.txt", .data = "base" },
        .{ .name = "overrides\\options.txt", .data = "lang:en_us" },
        .{ .name = "client-overrides/config/settings.txt", .data = "client" },
        .{ .name = "server-overrides/server.properties", .data = "ignored" },
    });
    defer a.free(zip_bytes);

    try tmp.dir.writeFile(io, .{ .sub_path = "pack.mrpack", .data = zip_bytes });
    const mrpack_path = try std.fmt.allocPrint(a, "{s}/pack.mrpack", .{root});
    defer a.free(mrpack_path);
    const inst_dir = try std.fmt.allocPrint(a, "{s}/inst", .{root});
    defer a.free(inst_dir);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var files: pack.Files = .{};
    const roots = &.{ "overrides", "client-overrides" };
    const copied = try pack.extractOverrides(arena.allocator(), io, mrpack_path, inst_dir, roots, &files);
    try std.testing.expectEqual(@as(usize, 3), copied);

    const settings = try tmp.dir.readFileAlloc(io, "inst/config/settings.txt", a, .limited(64));
    defer a.free(settings);
    try std.testing.expectEqualStrings("client", settings);

    const options = try tmp.dir.readFileAlloc(io, "inst/options.txt", a, .limited(64));
    defer a.free(options);
    try std.testing.expectEqualStrings("lang:en_us", options);

    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, "inst/server.properties", .{}));

    const evil_zip = try buildStoreZip(a, &.{
        .{ .name = "overrides/../../evil.txt", .data = "bad" },
    });
    defer a.free(evil_zip);
    try tmp.dir.writeFile(io, .{ .sub_path = "evil.mrpack", .data = evil_zip });
    const evil_path = try std.fmt.allocPrint(a, "{s}/evil.mrpack", .{root});
    defer a.free(evil_path);
    try std.testing.expectError(error.ZipBadFilename, pack.extractOverrides(arena.allocator(), io, evil_path, inst_dir, roots, &files));

    const reserved_zip = try buildStoreZip(a, &.{
        .{ .name = "overrides/zigniter.instance.json", .data = "{}" },
    });
    defer a.free(reserved_zip);
    try tmp.dir.writeFile(io, .{ .sub_path = "reserved.mrpack", .data = reserved_zip });
    const reserved_path = try std.fmt.allocPrint(a, "{s}/reserved.mrpack", .{root});
    defer a.free(reserved_path);
    try std.testing.expectError(mojang.Error.UnsafePath, pack.extractOverrides(arena.allocator(), io, reserved_path, inst_dir, roots, &files));
}

test "importModpack integrates end-to-end with local cached Quilt version and overrides" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    try pack_test.cacheVanilla(a, io, tmp.dir);
    const loader_id = "quilt-loader-0.30.2-test-game";
    try tmp.dir.createDirPath(io, "versions/" ++ loader_id);
    try tmp.dir.writeFile(io, .{ .sub_path = "versions/" ++ loader_id ++ "/" ++ loader_id ++ ".json", .data =
        \\{"id":"quilt-loader-0.30.2-test-game","inheritsFrom":"test-game","mainClass":"Quilt"}
    });

    // Pre-populate a verified mod file to test skip + sha512 verification without network
    const mod_bytes = "fake-mod-jar";
    var mod_sha1: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(mod_bytes, &mod_sha1, .{});
    const mod_sha1_hex = std.fmt.bytesToHex(mod_sha1, .lower);
    var mod_sha512: [64]u8 = undefined;
    std.crypto.hash.sha2.Sha512.hash(mod_bytes, &mod_sha512, .{});
    const mod_sha512_hex = std.fmt.bytesToHex(mod_sha512, .lower);

    try tmp.dir.createDirPath(io, "instances/PackTest/mods");
    try tmp.dir.writeFile(io, .{ .sub_path = "instances/PackTest/mods/sample.jar", .data = mod_bytes });

    const mrpack_index = try std.fmt.allocPrint(a,
        \\{{
        \\  "formatVersion": 1,
        \\  "game": "minecraft",
        \\  "name": "PackTest",
        \\  "versionId": "release-1",
        \\  "files": [
        \\    {{
        \\      "path": "mods/sample.jar",
        \\      "hashes": {{ "sha1": "{s}", "sha512": "{s}" }},
        \\      "downloads": ["https://cdn.modrinth.com/sample.jar"],
        \\      "fileSize": {d}
        \\    }}
        \\  ],
        \\  "dependencies": {{
        \\    "minecraft": "test-game",
        \\    "quilt-loader": "0.30.2"
        \\  }}
        \\}}
    , .{ &mod_sha1_hex, &mod_sha512_hex, mod_bytes.len });
    defer a.free(mrpack_index);

    const pack_zip = try buildStoreZip(a, &.{
        .{ .name = "modrinth.index.json", .data = mrpack_index },
        .{ .name = "overrides/config/pack.cfg", .data = "ok=true" },
    });
    defer a.free(pack_zip);
    try tmp.dir.writeFile(io, .{ .sub_path = "pack.mrpack", .data = pack_zip });
    const pack_path = try std.fmt.allocPrint(a, "{s}/pack.mrpack", .{root});
    defer a.free(pack_path);

    const eng = try engine_mod.Engine.init(a, .{ .root_dir = root });
    defer eng.deinit();

    const res = try eng.importMrpack(.{
        .mrpack_path = pack_path,
        .ram_mb = 3072,
    });
    defer res.deinit(a);

    try std.testing.expectEqualStrings("PackTest", res.instance_name);
    try std.testing.expectEqualStrings(loader_id, res.version_id);
    try std.testing.expectEqual(@as(usize, 1), res.files_skipped);
    try std.testing.expectEqual(@as(usize, 1), res.overrides_copied);

    const loaded = try eng.loadInstance("PackTest");
    defer loaded.deinit();
    try std.testing.expectEqual(@as(?u32, 3072), loaded.value.ram_mb);
    try std.testing.expectEqual(modloaders.Kind.quilt, loaded.value.modloader.?.type);
    const baseline = loaded.value.pack.?;
    try std.testing.expectEqual(.modrinth, baseline.provider);
    try std.testing.expectEqualStrings("release-1", baseline.version);
    try std.testing.expectEqual(@as(usize, 2), baseline.files.len);
    try std.testing.expectEqualStrings("mods/sample.jar", baseline.files[0].path);
    try std.testing.expectEqualStrings(&mod_sha512_hex, baseline.files[0].sha512.?);
    try std.testing.expectEqual(.override, baseline.files[1].origin);
    try std.testing.expectEqualStrings("config/pack.cfg", baseline.files[1].path);
}
