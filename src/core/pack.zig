const std = @import("std");
const engine = @import("engine.zig");
const mojang = @import("mojang.zig");
const downloader = @import("downloader.zig");
const modloaders = @import("modloaders.zig");
const instances = @import("instance.zig");

pub const LoaderSpec = struct {
    kind: modloaders.Kind,
    version: []const u8,
};

pub const Files = std.StringArrayHashMapUnmanaged(instances.PackFile);

pub fn normalizePath(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (!mojang.isSafeRelativePath(raw)) return error.UnsafePath;
    var components = std.mem.splitAny(u8, raw, "/\\");
    const first = components.next().?;
    if (std.ascii.eqlIgnoreCase(first, instances.config_file) or
        std.ascii.eqlIgnoreCase(first, "zigniter.mods.json") or
        std.ascii.startsWithIgnoreCase(first, "._zigniter_pack_")) return error.UnsafePath;
    if (!mojang.isSafeVersionId(first)) return error.UnsafePath;
    while (components.next()) |part| {
        if (!mojang.isSafeVersionId(part)) return error.UnsafePath;
    }
    const path = try a.dupe(u8, raw);
    std.mem.replaceScalar(u8, path, '\\', '/');
    return path;
}

pub fn pathKey(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return if (@import("builtin").os.tag == .windows) try std.ascii.allocLowerString(a, path) else path;
}

pub fn checkDestination(io: std.Io, base: std.Io.Dir, path: []const u8) !void {
    var offset: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, offset, '/')) |separator| {
        const stat = base.statFile(io, path[0..separator], .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        if (stat.kind != .directory) return error.UnsafePath;
        offset = separator + 1;
    }
    const stat = base.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind != .file) return error.UnsafePath;
}

pub fn checkInstanceDirectory(io: std.Io, root_path: []const u8, name: []const u8) !void {
    const root = try std.Io.Dir.cwd().openDir(io, root_path, .{});
    defer root.close(io);
    const subdir = root.openDir(io, "instances", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer subdir.close(io);
    const existing = subdir.openDir(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    existing.close(io);
}

pub fn checkInstanceFile(io: std.Io, instance_dir: []const u8, path: []const u8) !void {
    const base = std.Io.Dir.cwd().openDir(io, instance_dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer base.close(io);
    try checkDestination(io, base, path);
}

pub fn checkInstance(a: std.mem.Allocator, io: std.Io, dir: []const u8, overwrite: bool) !void {
    if (overwrite) return;
    if (instances.load(a, io, dir)) |existing| {
        existing.deinit();
        return error.InstanceAlreadyExists;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
}

pub fn prepare(a: std.mem.Allocator, eng: *engine.Engine, minecraft: []const u8, loader: ?LoaderSpec) !struct {
    version_id: []const u8,
    loader: ?instances.Modloader,
} {
    if (loader) |spec| {
        const installed = try eng.installModloaderInternal(spec.kind, minecraft, spec.version);
        defer installed.deinit(eng.allocator);
        return .{
            .version_id = try a.dupe(u8, installed.id),
            .loader = .{ .type = spec.kind, .version = try a.dupe(u8, installed.loader_version) },
        };
    }
    try eng.prepareVersionInternal(minecraft);
    return .{ .version_id = minecraft, .loader = null };
}

pub fn download(eng: *engine.Engine, tasks: []const downloader.Task) !downloader.Stats {
    if (eng.isCancelled()) return error.Canceled;
    eng.emitStage("Downloading modpack files");
    return downloader.downloadAll(eng.allocator, eng.io(), tasks, .{
        .concurrency = eng.max_concurrent_downloads,
        .on_progress = engine.Engine.onDownloadProgress,
        .on_failure = engine.Engine.onDownloadFailure,
        .userdata = eng,
        .cancel_flag = &eng.cancelled,
    });
}

fn fingerprint(io: std.Io, dir: std.Io.Dir, path: []const u8) !struct { size: u64, sha512: [128]u8 } {
    const file = try dir.openFile(io, path, .{ .mode = .read_only });
    defer file.close(io);
    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var hash = std.crypto.hash.sha2.Sha512.init(.{});
    var size: u64 = 0;
    while (true) {
        var bytes: [8192]u8 = undefined;
        const count = try reader.interface.readSliceShort(&bytes);
        if (count == 0) break;
        hash.update(bytes[0..count]);
        size += count;
    }
    return .{ .size = size, .sha512 = std.fmt.bytesToHex(hash.finalResult(), .lower) };
}

fn recordFile(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, files: *Files, file: instances.PackFile) !void {
    const digest = try fingerprint(io, dir, file.path);
    var entry = file;
    entry.sha512 = try a.dupe(u8, &digest.sha512);
    entry.size = digest.size;
    try files.put(a, try pathKey(a, entry.path), entry);
}

pub fn finalize(
    a: std.mem.Allocator,
    eng: *engine.Engine,
    archive_path: []const u8,
    instance_dir: []const u8,
    roots: []const []const u8,
    files: *Files,
    config: instances.Config,
) !usize {
    if (eng.isCancelled()) return error.Canceled;
    eng.emitStage("Extracting modpack overrides");
    const copied = try extractOverrides(a, eng.io(), archive_path, instance_dir, roots, files);
    const dir = try std.Io.Dir.cwd().openDir(eng.io(), instance_dir, .{});
    defer dir.close(eng.io());
    for (files.values()) |*file| {
        if (eng.isCancelled()) return error.Canceled;
        if (file.origin == .override) continue;
        const digest = try fingerprint(eng.io(), dir, file.path);
        file.sha512 = try a.dupe(u8, &digest.sha512);
        file.size = digest.size;
    }
    var complete = config;
    complete.pack.?.files = files.values();
    try instances.save(a, eng.io(), instance_dir, complete);
    return copied;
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

pub fn readManifest(a: std.mem.Allocator, io: std.Io, archive_path: []const u8, entry_name: []const u8, invalid_manifest: anyerror) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, archive_path, .{ .mode = .read_only });
    defer file.close(io);

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var iter = try std.zip.Iterator.init(&reader);
    var filename_buf: [4096]u8 = undefined;

    while (try iter.next()) |entry| {
        const name = try entry.getFilename(&reader, &filename_buf, .{ .allow_backslashes = true });
        if (!std.mem.eql(u8, name, entry_name)) continue;
        if (entry.uncompressed_size > 16 * 1024 * 1024) return invalid_manifest;

        var writer: std.Io.Writer.Allocating = .init(a);
        defer writer.deinit();
        try entry.extractTo(&reader, &writer.writer);
        return writer.toOwnedSlice();
    }

    return invalid_manifest;
}

fn copyOverrideTree(
    a: std.mem.Allocator,
    io: std.Io,
    tmp_dir: std.Io.Dir,
    subdir_name: []const u8,
    dest_dir: std.Io.Dir,
    files: *Files,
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
        const path = try normalizePath(a, ent.path);
        try checkDestination(io, dest_dir, path);
        try recordFile(a, io, src_dir, files, .{ .path = path, .origin = .override });
        try src_dir.copyFile(ent.path, dest_dir, path, io, .{ .make_path = true, .replace = true });
        copied += 1;
    }
    return copied;
}

pub fn extractOverrides(
    a: std.mem.Allocator,
    io: std.Io,
    archive_path: []const u8,
    instance_dir: []const u8,
    roots: []const []const u8,
    files: *Files,
) !usize {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, instance_dir);

    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try std.fmt.allocPrint(a, "{s}/._zigniter_pack_{s}", .{ instance_dir, &rand_hex });
    defer a.free(tmp_path);
    try cwd.createDir(io, tmp_path, .default_dir);
    defer cwd.deleteTree(io, tmp_path) catch {};

    {
        var tmp_dir = try cwd.openDir(io, tmp_path, .{ .iterate = true });
        defer tmp_dir.close(io);

        const archive = try cwd.openFile(io, archive_path, .{ .mode = .read_only });
        defer archive.close(io);

        var read_buf: [4096]u8 = undefined;
        var reader = archive.reader(io, &read_buf);
        var iter = try std.zip.Iterator.init(&reader);
        var filename_buf: [4096]u8 = undefined;

        while (try iter.next()) |entry| {
            const name = try entry.getFilename(&reader, &filename_buf, .{ .allow_backslashes = true });
            if (!mojang.isSafeRelativePath(name)) return mojang.Error.UnsafePath;
            const separator = std.mem.indexOfAny(u8, name, "/\\") orelse continue;
            if (name.len == separator + 1) continue;
            for (roots) |root| {
                if (!std.mem.eql(u8, name[0..separator], root)) continue;
                const relative = std.mem.trimEnd(u8, name[separator + 1 ..], "/\\");
                const path = try normalizePath(a, relative);
                if (files.get(try pathKey(a, path))) |file| {
                    if (file.origin == .manual) return error.ModpackManualFileConflict;
                }
                try entry.extract(&reader, .{ .allow_backslashes = true }, &filename_buf, tmp_dir);
                break;
            }
        }

        var inst_dir = try cwd.openDir(io, instance_dir, .{});
        defer inst_dir.close(io);

        var total: usize = 0;
        for (roots) |root| total += try copyOverrideTree(a, io, tmp_dir, root, inst_dir, files);
        return total;
    }
}
