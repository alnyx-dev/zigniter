const std = @import("std");
const builtin = @import("builtin");
const engine_mod = @import("engine.zig");
const mojang = @import("mojang.zig");
const downloader = @import("downloader.zig");
const modloaders = @import("modloaders.zig");
const instances = @import("instance.zig");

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

const LoaderSpec = struct {
    kind: modloaders.Kind,
    version: []const u8,
};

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

pub fn sanitizeInstanceName(a: std.mem.Allocator, raw_name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    for (raw_name) |c| {
        if (std.ascii.isControl(c)) continue;
        if (std.mem.indexOfScalar(u8, "/\\:<>\"|?*", c) != null) {
            try out.append(a, '-');
        } else {
            try out.append(a, c);
        }
    }

    const trimmed = std.mem.trim(u8, out.items, " .");
    if (trimmed.len == 0) return mojang.Error.UnsafePath;
    const copy = try a.dupe(u8, trimmed);
    out.deinit(a);
    if (!mojang.isSafeVersionId(copy)) {
        a.free(copy);
        return mojang.Error.UnsafePath;
    }
    return copy;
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

fn isSafeMrpackFilePath(rel_path: []const u8) bool {
    if (!mojang.isSafeRelativePath(rel_path)) return false;
    if (std.ascii.eqlIgnoreCase(rel_path, "zigniter.instance.json")) return false;
    return true;
}

fn shouldIncludeFile(file: IndexFile, include_optional: bool) !bool {
    const env = file.env orelse return true;
    const client = env.client orelse return true;
    if (std.mem.eql(u8, client, "required")) return true;
    if (std.mem.eql(u8, client, "optional")) return include_optional;
    if (std.mem.eql(u8, client, "unsupported")) return false;
    return Error.InvalidMrpack;
}

fn readIndexFromArchive(a: std.mem.Allocator, io: std.Io, mrpack_path: []const u8) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, mrpack_path, .{ .mode = .read_only });
    defer file.close(io);

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var iter = try std.zip.Iterator.init(&reader);
    var filename_buf: [4096]u8 = undefined;

    while (try iter.next()) |entry| {
        const name = try entry.getFilename(&reader, &filename_buf, .{ .allow_backslashes = true });
        if (!std.mem.eql(u8, name, "modrinth.index.json")) continue;
        if (entry.uncompressed_size > 16 * 1024 * 1024) return Error.InvalidMrpack;

        var writer: std.Io.Writer.Allocating = .init(a);
        defer writer.deinit();
        try entry.extractTo(&reader, &writer.writer);
        return try a.dupe(u8, writer.written());
    }

    return Error.InvalidMrpack;
}

fn copyOverrideTree(
    a: std.mem.Allocator,
    io: std.Io,
    tmp_dir: std.Io.Dir,
    subdir_name: []const u8,
    dest_dir: std.Io.Dir,
) !usize {
    var src_dir = tmp_dir.openDir(io, subdir_name, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer src_dir.close(io);

    var copied: usize = 0;
    var walker = try src_dir.walk(a);
    defer walker.deinit();

    while (try walker.next(io)) |ent| {
        if (ent.kind != .file) continue;
        if (!isSafeMrpackFilePath(ent.path)) return mojang.Error.UnsafePath;
        try src_dir.copyFile(ent.path, dest_dir, ent.path, io, .{ .make_path = true, .replace = true });
        copied += 1;
    }
    return copied;
}

fn extractOverrides(a: std.mem.Allocator, io: std.Io, mrpack_path: []const u8, instance_dir: []const u8) !usize {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, instance_dir);

    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try std.fmt.allocPrint(a, "{s}/._zigniter_mrpack_{s}", .{ instance_dir, &rand_hex });
    defer a.free(tmp_path);
    defer cwd.deleteTree(io, tmp_path) catch {};

    try cwd.createDirPath(io, tmp_path);

    {
        var tmp_dir = try cwd.openDir(io, tmp_path, .{ .iterate = true });
        defer tmp_dir.close(io);

        const archive = try cwd.openFile(io, mrpack_path, .{ .mode = .read_only });
        defer archive.close(io);

        var read_buf: [4096]u8 = undefined;
        var reader = archive.reader(io, &read_buf);
        var iter = try std.zip.Iterator.init(&reader);
        var filename_buf: [4096]u8 = undefined;

        while (try iter.next()) |entry| {
            const name = try entry.getFilename(&reader, &filename_buf, .{ .allow_backslashes = true });
            if (!mojang.isSafeRelativePath(name)) return mojang.Error.UnsafePath;
            if (std.mem.startsWith(u8, name, "overrides/") or
                std.mem.startsWith(u8, name, "overrides\\") or
                std.mem.startsWith(u8, name, "client-overrides/") or
                std.mem.startsWith(u8, name, "client-overrides\\"))
            {
                try entry.extract(&reader, .{ .allow_backslashes = true }, &filename_buf, tmp_dir);
            }
        }

        var inst_dir = try cwd.openDir(io, instance_dir, .{});
        defer inst_dir.close(io);

        var total: usize = 0;
        total += try copyOverrideTree(a, io, tmp_dir, "overrides", inst_dir);
        total += try copyOverrideTree(a, io, tmp_dir, "client-overrides", inst_dir);
        return total;
    }
}

pub fn importModpack(eng: *engine_mod.Engine, opts: ImportOptions) !ImportResult {
    eng.resetCancel();
    if (eng.isCancelled()) return error.Canceled;

    const io = eng.io();
    var arena: std.heap.ArenaAllocator = .init(eng.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    eng.emitStage("Reading modpack manifest");
    const index_raw = try readIndexFromArchive(a, io, opts.mrpack_path);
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
    if (!opts.overwrite) {
        if (instances.load(a, io, inst_dir)) |existing| {
            existing.deinit();
            return error.InstanceAlreadyExists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }

    var tasks: std.ArrayList(downloader.Task) = .empty;
    var seen_paths: std.StringHashMapUnmanaged(void) = .empty;

    for (idx.files) |file| {
        if (!try shouldIncludeFile(file, opts.include_optional)) continue;
        if (!isSafeMrpackFilePath(file.path)) return mojang.Error.UnsafePath;

        const url = pickDownloadUrl(file.downloads) orelse return Error.InvalidMrpack;
        const sha1 = file.hashes.sha1;
        const sha512 = file.hashes.sha512;
        if (sha1 == null and sha512 == null) return Error.InvalidMrpack;

        const dest = try std.fmt.allocPrint(a, "{s}/{s}", .{ inst_dir, file.path });
        const gop = try seen_paths.getOrPut(a, dest);
        if (gop.found_existing) continue;

        try tasks.append(a, .{
            .url = url,
            .dest_path = dest,
            .sha1 = sha1,
            .sha512 = sha512,
            .size = file.fileSize,
        });
    }

    var version_id: []const u8 = deps.mc_version;
    var loader_kind: ?modloaders.Kind = null;
    var loader_version: ?[]const u8 = null;

    if (deps.loader) |ldr| {
        const installed = try eng.installModloaderLocked(ldr.kind, deps.mc_version, ldr.version);
        errdefer installed.deinit(eng.allocator);
        version_id = try a.dupe(u8, installed.id);
        loader_kind = ldr.kind;
        loader_version = try a.dupe(u8, installed.loader_version);
        installed.deinit(eng.allocator);
    } else {
        try eng.prepareVersionLocked(deps.mc_version);
    }

    if (eng.isCancelled()) return error.Canceled;

    var dl_stats: downloader.Stats = .{ .total = 0, .downloaded = 0, .skipped = 0, .bytes_downloaded = 0 };
    if (tasks.items.len > 0) {
        var stage_buf: [160]u8 = undefined;
        const msg = try std.fmt.bufPrint(&stage_buf, "Downloading modpack files ({d} entries)", .{tasks.items.len});
        eng.emitStage(msg);

        dl_stats = try downloader.downloadAll(eng.allocator, io, tasks.items, .{
            .concurrency = eng.max_concurrent_downloads,
            .on_progress = engine_mod.Engine.onDownloadProgress,
            .on_failure = engine_mod.Engine.onDownloadFailure,
            .userdata = eng,
            .cancel_flag = &eng.cancelled,
        });
    }

    if (eng.isCancelled()) return error.Canceled;

    eng.emitStage("Extracting modpack overrides");
    const overrides_copied = try extractOverrides(a, io, opts.mrpack_path, inst_dir);

    try instances.save(a, io, inst_dir, .{
        .name = instance_name,
        .version_id = version_id,
        .modloader = if (loader_kind) |k| .{ .type = k, .version = loader_version.? } else null,
        .ram_mb = opts.ram_mb,
        .account_name = opts.account_name,
    });

    const out_name = try eng.allocator.dupe(u8, instance_name);
    errdefer eng.allocator.free(out_name);
    const out_ver = try eng.allocator.dupe(u8, version_id);
    errdefer eng.allocator.free(out_ver);
    const out_mc = try eng.allocator.dupe(u8, deps.mc_version);
    errdefer eng.allocator.free(out_mc);
    const out_loader_ver: ?[]u8 = if (loader_version) |lv| try eng.allocator.dupe(u8, lv) else null;

    return .{
        .instance_name = out_name,
        .version_id = out_ver,
        .minecraft_version = out_mc,
        .loader_kind = loader_kind,
        .loader_version = out_loader_ver,
        .files_downloaded = dl_stats.downloaded,
        .files_skipped = dl_stats.skipped,
        .overrides_copied = overrides_copied,
    };
}

fn testCrc32(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data) |byte| {
        crc ^= byte;
        for (0..8) |_| {
            const mask = @as(u32, 0) -% (crc & 1);
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    return ~crc;
}

const ZipEntryInput = struct {
    name: []const u8,
    data: []const u8,
};

fn buildStoreZip(a: std.mem.Allocator, entries: []const ZipEntryInput) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    const CentralEntry = struct {
        name: []const u8,
        crc: u32,
        len: u32,
        offset: u32,
    };
    var central: std.ArrayList(CentralEntry) = .empty;
    defer central.deinit(a);

    for (entries) |ent| {
        const offset: u32 = @intCast(out.items.len);
        const crc = testCrc32(ent.data);
        const len: u32 = @intCast(ent.data.len);
        const nlen: u16 = @intCast(ent.name.len);

        try out.appendSlice(a, &.{ 0x50, 0x4b, 0x03, 0x04 }); // local header
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 20)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0))); // store
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, crc)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, len)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, len)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, nlen)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, ent.name);
        try out.appendSlice(a, ent.data);

        try central.append(a, .{ .name = ent.name, .crc = crc, .len = len, .offset = offset });
    }

    const cd_offset: u32 = @intCast(out.items.len);
    for (central.items) |c| {
        const nlen: u16 = @intCast(c.name.len);
        try out.appendSlice(a, &.{ 0x50, 0x4b, 0x01, 0x02 });
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 20)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 20)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, c.crc)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, c.len)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, c.len)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, nlen)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, 0)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, c.offset)));
        try out.appendSlice(a, c.name);
    }

    const cd_size: u32 = @intCast(out.items.len - cd_offset);
    const count: u16 = @intCast(central.items.len);
    try out.appendSlice(a, &.{ 0x50, 0x4b, 0x05, 0x06 });
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, count)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, count)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, cd_size)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, cd_offset)));
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, 0)));
    return try out.toOwnedSlice(a);
}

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

    const copied = try extractOverrides(a, io, mrpack_path, inst_dir);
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
    try std.testing.expectError(error.ZipBadFilename, extractOverrides(a, io, evil_path, inst_dir));

    const reserved_zip = try buildStoreZip(a, &.{
        .{ .name = "overrides/zigniter.instance.json", .data = "{}" },
    });
    defer a.free(reserved_zip);
    try tmp.dir.writeFile(io, .{ .sub_path = "reserved.mrpack", .data = reserved_zip });
    const reserved_path = try std.fmt.allocPrint(a, "{s}/reserved.mrpack", .{root});
    defer a.free(reserved_path);
    try std.testing.expectError(mojang.Error.UnsafePath, extractOverrides(a, io, reserved_path, inst_dir));
}

test "importModpack integrates end-to-end with local cached Quilt version and overrides" {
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
    const loader_id = "quilt-loader-0.30.2-test-game";
    for ([_][]const u8{
        "versions/test-game",
        "versions/" ++ loader_id,
        "assets/indexes",
        runtime_dir ++ "/bin",
    }) |dir| try tmp.dir.createDirPath(io, dir);

    const index_json = "{\"objects\":{}}";
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(index_json, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower);
    const parent_json = try std.fmt.allocPrint(a,
        \\{{"id":"test-game","mainClass":"Vanilla","assetIndex":{{"id":"fixture","sha1":"{s}","size":{d},"url":""}}}}
    , .{ &hash, index_json.len });
    defer a.free(parent_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/indexes/fixture.json", .data = index_json });
    try tmp.dir.writeFile(io, .{ .sub_path = "versions/test-game/test-game.json", .data = parent_json });
    try tmp.dir.writeFile(io, .{ .sub_path = "versions/test-game/test-game.jar", .data = "local artifact" });
    try tmp.dir.writeFile(io, .{ .sub_path = "versions/" ++ loader_id ++ "/" ++ loader_id ++ ".json", .data =
        \\{"id":"quilt-loader-0.30.2-test-game","inheritsFrom":"test-game","mainClass":"Quilt"}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = executable_path, .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = runtime_dir ++ "/.zigniter-stamp", .data = "major=8\nfixture" });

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
}
