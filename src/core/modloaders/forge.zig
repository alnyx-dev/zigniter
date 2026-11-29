const http = @import("../http.zig");
const std = @import("std");
const mojang = @import("../mojang.zig");
const modloaders = @import("../modloaders.zig");
const downloader = @import("../downloader.zig");
const Engine = @import("../engine.zig").Engine;
const java = @import("../java.zig");
const runner = @import("../runner.zig");

const forge_repo = "https://maven.minecraftforge.net";
const neo_repo = "https://maven.neoforged.net/releases";
const forge_promotions = "https://files.minecraftforge.net/net/minecraftforge/forge/promotions_slim.json";

const Profile = struct {
    spec: ?u32 = null,
    minecraft: ?[]const u8 = null,
    json: []const u8 = "/version.json",
    versionInfo: ?std.json.Value = null,
    install: ?struct { path: []const u8, filePath: []const u8, minecraft: []const u8 } = null,
    libraries: []const mojang.Library = &.{},
    data: std.json.ArrayHashMap(struct { client: ?[]const u8 = null }) = .{},
    processors: []const Processor = &.{},
};

const Processor = struct {
    sides: ?[]const []const u8 = null,
    jar: []const u8,
    classpath: []const []const u8 = &.{},
    args: []const []const u8 = &.{},
    outputs: ?std.json.ArrayHashMap([]const u8) = null,

    fn isClient(self: Processor) bool {
        for (self.sides orelse return true) |side| {
            if (std.mem.eql(u8, side, "client")) return true;
        }
        return false;
    }
};

fn neoLegacy(game: []const u8) bool {
    return std.mem.eql(u8, game, "1.20.1");
}

const NeoFilter = struct {
    prefix: []const u8,
    tag: ?[]const u8,
};

fn neoFilter(a: std.mem.Allocator, game: []const u8) !NeoFilter {
    if (neoLegacy(game)) return .{ .prefix = "1.20.1-", .tag = null };
    const dash = std.mem.indexOfScalar(u8, game, '-');
    const base_game = if (dash) |idx| game[0..idx] else game;
    const tag: ?[]const u8 = if (dash) |idx| blk: {
        const t = game[idx + 1 ..];
        if (t.len == 0) return error.UnsupportedGameVersion;
        break :blk t;
    } else null;

    var parts = std.mem.splitScalar(u8, base_game, '.');
    const major = parts.first();
    const minor = parts.next() orelse return error.UnsupportedGameVersion;
    const patch = parts.next();
    if (parts.next() != null) return error.UnsupportedGameVersion;
    const major_num = std.fmt.parseInt(u32, major, 10) catch return error.UnsupportedGameVersion;
    const minor_num = std.fmt.parseInt(u32, minor, 10) catch return error.UnsupportedGameVersion;
    const patch_num = std.fmt.parseInt(u32, patch orelse "0", 10) catch return error.UnsupportedGameVersion;
    if (major_num >= 26) {
        return .{
            .prefix = try std.fmt.allocPrint(a, "{d}.{d}.{d}.", .{ major_num, minor_num, patch_num }),
            .tag = tag,
        };
    }
    if (tag == null and major_num == 1 and (minor_num > 20 or (minor_num == 20 and patch_num >= 2))) {
        return .{
            .prefix = try std.fmt.allocPrint(a, "{d}.{d}.", .{ minor_num, patch_num }),
            .tag = null,
        };
    }
    return error.UnsupportedGameVersion;
}

fn neoVersionPrefix(a: std.mem.Allocator, game: []const u8) ![]const u8 {
    return (try neoFilter(a, game)).prefix;
}

fn parseForgeMavenMetadata(
    a: std.mem.Allocator,
    raw_xml: []const u8,
    game: []const u8,
    recommended: ?[]const u8,
    latest: ?[]const u8,
) ![]const modloaders.Version {
    const prefix = try std.fmt.allocPrint(a, "{s}-", .{game});
    var results: std.ArrayList(modloaders.Version) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, raw_xml, pos, "<version>")) |open_idx| {
        const val_start = open_idx + "<version>".len;
        const close_idx = std.mem.indexOfPos(u8, raw_xml, val_start, "</version>") orelse break;
        pos = close_idx + "</version>".len;

        const full_ver = std.mem.trim(u8, raw_xml[val_start..close_idx], " \t\r\n");
        if (!std.mem.startsWith(u8, full_ver, prefix)) continue;
        const ver = full_ver[prefix.len..];
        if (ver.len == 0) continue;
        if ((try seen.getOrPut(a, ver)).found_existing) continue;

        const is_stable = if (recommended) |rec|
            std.mem.eql(u8, ver, rec)
        else if (latest) |lat|
            std.mem.eql(u8, ver, lat)
        else
            false;
        try results.append(a, .{ .version = ver, .stable = is_stable });
    }

    if (recommended) |rec| {
        if (!seen.contains(rec)) {
            try seen.put(a, rec, {});
            try results.append(a, .{ .version = rec, .stable = true });
        }
    }
    if (latest) |lat| {
        if (!seen.contains(lat)) {
            try seen.put(a, lat, {});
            try results.append(a, .{ .version = lat, .stable = recommended == null });
        }
    }

    std.mem.sort(modloaders.Version, results.items, {}, modloaders.preferNewest);
    return results.items;
}

/// Returned versions are allocated through the caller's arena.
pub fn list(a: std.mem.Allocator, io: std.Io, kind: modloaders.Kind, game: []const u8) ![]const modloaders.Version {
    return listWithCancel(a, io, kind, game, null);
}

pub fn listWithCancel(
    a: std.mem.Allocator,
    io: std.Io,
    kind: modloaders.Kind,
    game: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) ![]const modloaders.Version {
    if (kind == .forge) {
        var promo_err: ?anyerror = null;
        var recommended: ?[]const u8 = null;
        var latest: ?[]const u8 = null;
        if (http.fetchBytesWithCancel(a, io, forge_promotions, cancel_flag)) |last| {
            const Promotions = struct { promos: std.json.ArrayHashMap([]const u8) };
            if (std.json.parseFromSliceLeaky(Promotions, a, last, .{ .ignore_unknown_fields = true })) |promos| {
                recommended = promos.promos.map.get(try std.fmt.allocPrint(a, "{s}-recommended", .{game}));
                latest = promos.promos.map.get(try std.fmt.allocPrint(a, "{s}-latest", .{game}));
            } else |err| {
                if (err == error.OutOfMemory) return err;
                promo_err = err;
            }
        } else |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            promo_err = err;
        }

        if (http.fetchBytesWithCancel(a, io, forge_repo ++ "/net/minecraftforge/forge/maven-metadata.xml", cancel_flag)) |xml_raw| {
            return try parseForgeMavenMetadata(a, xml_raw, game, recommended, latest);
        } else |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            if (promo_err) |perr| return perr;
            var results: std.ArrayList(modloaders.Version) = .empty;
            if (recommended) |ver| try results.append(a, .{ .version = ver, .stable = true });
            if (latest) |ver| {
                if (recommended == null or !std.mem.eql(u8, recommended.?, ver)) {
                    try results.append(a, .{ .version = ver, .stable = false });
                }
            }
            return results.items;
        }
    }

    const filter = try neoFilter(a, game);
    const raw = try http.fetchBytesWithCancel(a, io, if (neoLegacy(game))
        "https://maven.neoforged.net/api/maven/versions/releases/net/neoforged/forge"
    else
        "https://maven.neoforged.net/api/maven/versions/releases/net/neoforged/neoforge", cancel_flag);
    const Versions = struct { versions: []const []const u8 };
    const data = try std.json.parseFromSliceLeaky(Versions, a, raw, .{ .ignore_unknown_fields = true });
    var versions: std.ArrayList(modloaders.Version) = .empty;
    for (data.versions) |ver| {
        if (!std.mem.startsWith(u8, ver, filter.prefix)) continue;
        if (filter.tag) |tag| {
            const plus_tag = try std.fmt.allocPrint(a, "+{s}", .{tag});
            if (!std.mem.endsWith(u8, ver, plus_tag)) continue;
        } else if (std.mem.indexOfScalar(u8, ver, '+') != null) {
            continue;
        }
        const suffix = ver[filter.prefix.len..];
        try versions.append(a, .{ .version = ver, .stable = std.mem.indexOfScalar(u8, suffix, '-') == null });
    }
    std.mem.sort(modloaders.Version, versions.items, {}, modloaders.preferNewest);
    return versions.items;
}

fn installerCoordinate(a: std.mem.Allocator, kind: modloaders.Kind, game: []const u8, version: []const u8) !mojang.MavenCoordinate {
    const name = if (kind == .forge) blk: {
        const prefix = try std.fmt.allocPrint(a, "{s}-", .{game});
        const full_version = if (std.mem.startsWith(u8, version, prefix)) version else try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, version });
        break :blk try std.fmt.allocPrint(a, "net.minecraftforge:forge:{s}:installer", .{full_version});
    } else blk: {
        const prefix = try neoVersionPrefix(a, game);
        const full_version = if (neoLegacy(game) and !std.mem.startsWith(u8, version, prefix))
            try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, version })
        else
            version;
        if (!std.mem.startsWith(u8, full_version, prefix)) return error.LoaderVersionNotFound;
        break :blk try std.fmt.allocPrint(a, "net.neoforged:{s}:{s}:installer", .{ if (neoLegacy(game)) "forge" else "neoforge", full_version });
    };
    const coordinate = try mojang.MavenCoordinate.parse(name);
    if (!std.mem.eql(u8, coordinate.classifier orelse "", "installer") or !std.mem.eql(u8, coordinate.extension, "jar")) {
        return error.InvalidMavenCoordinate;
    }
    return coordinate;
}

fn readInstallProfile(a: std.mem.Allocator, raw: []const u8) !Profile {
    const profile = try std.json.parseFromSliceLeaky(Profile, a, raw, .{ .ignore_unknown_fields = true });
    if ((profile.spec orelse 0) > 1) return error.UnsupportedInstallerSpec;
    if (profile.versionInfo != null and profile.install == null) return error.InvalidInstallerProfile;
    return profile;
}

pub fn writeProfile(eng: *Engine, a: std.mem.Allocator, kind: modloaders.Kind, game: []const u8, requested: ?[]const u8) !modloaders.Installed {
    const io = eng.io();
    const cwd = std.Io.Dir.cwd();
    const normalized_req = if (requested) |r| (if (r.len > 0) r else null) else null;
    const version = normalized_req orelse blk: {
        const versions = try listWithCancel(a, io, kind, game, &eng.cancelled);
        if (versions.len == 0) return error.LoaderVersionNotFound;
        break :blk versions[0].version;
    };
    const coord = try installerCoordinate(a, kind, game, version);
    const url = try mojang.mavenUrl(a, if (kind == .forge) forge_repo else neo_repo, try coord.relativePath(a));

    try cwd.createDirPath(io, eng.root_dir);
    const root = try runner.cleanRealPath(a, try cwd.realPathFileAlloc(io, eng.root_dir, a));
    var random: [12]u8 = undefined;
    io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    const temp_path = try std.fmt.allocPrint(a, "{s}/.zigniter-installer-{s}", .{ root, &hex });
    try cwd.createDir(io, temp_path, .default_dir);
    defer cwd.deleteTree(io, temp_path) catch {};
    var temp = try cwd.openDir(io, temp_path, .{ .iterate = true });
    defer temp.close(io);

    const installer_path = try std.fmt.allocPrint(a, "{s}/installer.jar", .{temp_path});
    const checksum_url = try std.fmt.allocPrint(a, "{s}.sha1", .{url});
    const checksum_raw = http.fetchBytesWithCancel(a, io, checksum_url, &eng.cancelled) catch |err| switch (err) {
        error.NotRetryableStatus => null,
        else => return err,
    };
    const checksum = if (checksum_raw) |raw| blk: {
        var tokens = std.mem.tokenizeAny(u8, raw, " \r\n\t");
        break :blk tokens.next() orelse return error.Sha1Mismatch;
    } else null;
    _ = try downloader.downloadAll(eng.allocator, io, &.{.{
        .url = url,
        .dest_path = installer_path,
        .sha1 = checksum,
    }}, .{ .cancel_flag = &eng.cancelled, .on_failure = Engine.onDownloadFailure, .userdata = eng });

    try extractInstaller(io, temp);
    const raw_profile = try temp.readFileAlloc(io, "install_profile.json", a, .limited(16 * 1024 * 1024));
    const profile = try readInstallProfile(a, raw_profile);
    if (!std.mem.eql(u8, profile.minecraft orelse if (profile.install) |install| install.minecraft else "", game)) {
        return error.InvalidInstallerProfile;
    }
    const raw_version = if (profile.versionInfo) |legacy| blk: {
        var value = legacy;
        if (value != .object) return error.InvalidInstallerProfile;
        if (value.object.get("inheritsFrom") == null) {
            try value.object.put(a, "inheritsFrom", .{ .string = game });
        }
        break :blk try std.json.Stringify.valueAlloc(a, value, .{});
    } else blk: {
        const path = if (std.mem.startsWith(u8, profile.json, "/")) profile.json[1..] else profile.json;
        if (!mojang.isSafeRelativePath(path)) return error.UnsafePath;
        break :blk try temp.readFileAlloc(io, path, a, .limited(16 * 1024 * 1024));
    };
    const version_meta = try std.json.parseFromSliceLeaky(mojang.VersionMeta, a, raw_version, .{ .ignore_unknown_fields = true });
    try modloaders.validateProfile(version_meta, game);
    try eng.prepareVersionInternal(game);

    const libraries = try std.fmt.allocPrint(a, "{s}/libraries", .{root});
    if (profile.versionInfo != null) {
        const install = profile.install.?;
        if (!mojang.isSafeVersionId(install.filePath)) return error.UnsafePath;
        const rel = try (try mojang.MavenCoordinate.parse(install.path)).relativePath(a);
        try copyLibrary(a, io, temp, install.filePath, libraries, rel);
    }

    if (temp.openDir(io, "maven", .{ .iterate = true })) |embedded_dir| {
        var embedded = embedded_dir;
        defer embedded.close(io);
        var walker = try embedded.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |file| {
            if (file.kind != .file) continue;
            try copyLibrary(a, io, embedded, file.path, libraries, file.path);
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    try downloadLibraries(eng, a, libraries, profile.libraries, version_meta.libraries);
    if (profile.processors.len > 0) {
        const parent = try mojang.resolveVersionChain(a, io, root, game, false);
        const proc_java = version_meta.javaVersion orelse parent.meta.javaVersion orelse mojang.JavaVersionInfo{};
        const java_exe = try java.ensureRuntime(eng, proc_java) orelse return error.JavaNotFound;
        defer eng.allocator.free(java_exe);
        const abs_java_exe = if (std.Io.Dir.path.isAbsolute(java_exe)) java_exe else try runner.cleanRealPath(a, try cwd.realPathFileAlloc(io, java_exe, a));
        const ctx: ProcessorContext = .{
            .a = a,
            .root = root,
            .libraries = libraries,
            .installer = installer_path,
            .temp = temp_path,
            .minecraft_jar = try std.fmt.allocPrint(a, "{s}/versions/{s}/{s}.jar", .{ root, parent.jar_id, parent.jar_id }),
            .profile = profile,
        };
        for (profile.processors) |processor| {
            if (eng.isCancelled()) return error.Canceled;
            if (processor.isClient()) try runProcessor(eng, ctx, abs_java_exe, processor);
        }
    }

    if (eng.isCancelled()) return error.Canceled;
    try modloaders.saveProfile(a, io, root, version_meta.id, raw_version);
    const loader_version = if (kind == .forge) coord.version[game.len + 1 ..] else coord.version;
    return .{ .id = version_meta.id, .loader_version = loader_version };
}

fn extractInstaller(io: std.Io, temp: std.Io.Dir) !void {
    const file = try temp.openFile(io, "installer.jar", .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_reader = file.reader(io, &buffer);
    var iter = try std.zip.Iterator.init(&file_reader);
    var filename_buf: [4096]u8 = undefined;
    while (try iter.next()) |entry| {
        const filename = try entry.getFilename(&file_reader, &filename_buf, .{});
        if (!mojang.isSafeRelativePath(filename)) return error.UnsafePath;
        if (std.mem.startsWith(u8, filename, "data/") or
            std.mem.startsWith(u8, filename, "maven/") or
            std.mem.endsWith(u8, filename, ".json") or
            (std.mem.indexOfScalar(u8, filename, '/') == null and std.mem.endsWith(u8, filename, ".jar")))
        {
            try entry.extract(&file_reader, .{}, &filename_buf, temp);
        }
    }
}

fn copyLibrary(a: std.mem.Allocator, io: std.Io, from: std.Io.Dir, source: []const u8, libraries: []const u8, rel: []const u8) !void {
    if (!mojang.isSafeRelativePath(rel)) return error.UnsafePath;
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ libraries, rel });
    try from.copyFile(source, .cwd(), path, io, .{ .make_path = true, .replace = true });
}

fn downloadLibraries(eng: *Engine, a: std.mem.Allocator, root: []const u8, install_libraries: []const mojang.Library, game_libraries: []const mojang.Library) !void {
    var tasks: std.ArrayList(downloader.Task) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for ([_][]const mojang.Library{ game_libraries, install_libraries }) |libraries| {
        for (libraries) |lib| {
            if (!mojang.isLibraryAllowed(lib)) continue;
            const art = try mojang.libraryArtifact(a, lib) orelse continue;
            // Generated client artifacts are validated after running processors.
            if (art.url.len == 0) continue;
            const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, art.path.? });
            if ((try seen.getOrPut(a, path)).found_existing) continue;
            try tasks.append(a, .{ .url = art.url, .dest_path = path, .sha1 = art.sha1, .size = art.size });
        }
    }
    eng.emitStage("Downloading Forge installer libraries");
    _ = try downloader.downloadAll(eng.allocator, eng.io(), tasks.items, .{
        .concurrency = eng.max_concurrent_downloads,
        .on_failure = Engine.onDownloadFailure,
        .userdata = eng,
        .cancel_flag = &eng.cancelled,
    });
}

const ProcessorContext = struct {
    a: std.mem.Allocator,
    root: []const u8,
    libraries: []const u8,
    installer: []const u8,
    temp: []const u8,
    minecraft_jar: []const u8,
    profile: Profile,

    fn library(self: ProcessorContext, name: []const u8) ![]const u8 {
        const rel = try (try mojang.MavenCoordinate.parse(name)).relativePath(self.a);
        return std.fmt.allocPrint(self.a, "{s}/{s}", .{ self.libraries, rel });
    }

    fn expand(self: ProcessorContext, raw: []const u8, depth: usize) error{ InvalidInstallerProfile, UnsafePath, InvalidMavenCoordinate, OutOfMemory }![]const u8 {
        if (depth >= 16) return error.InvalidInstallerProfile;
        if (raw.len >= 2 and raw[0] == '\'' and raw[raw.len - 1] == '\'') return raw[1 .. raw.len - 1];
        if (raw.len >= 2 and raw[0] == '[' and raw[raw.len - 1] == ']') {
            const name = raw[1 .. raw.len - 1];
            return self.library(if (std.mem.startsWith(u8, name, "maven:")) name[6..] else name);
        }
        var remaining = raw;
        var out: std.ArrayList(u8) = .empty;
        while (std.mem.indexOfScalar(u8, remaining, '{')) |start| {
            try out.appendSlice(self.a, remaining[0..start]);
            const end = std.mem.indexOfScalarPos(u8, remaining, start + 1, '}') orelse return error.InvalidInstallerProfile;
            try out.appendSlice(self.a, try self.value(remaining[start + 1 .. end], depth));
            remaining = remaining[end + 1 ..];
        }
        if (out.items.len == 0 and remaining.ptr == raw.ptr) return raw;
        try out.appendSlice(self.a, remaining);
        return out.items;
    }

    fn value(self: ProcessorContext, key: []const u8, depth: usize) ![]const u8 {
        if (std.mem.eql(u8, key, "SIDE")) return "client";
        if (std.mem.eql(u8, key, "ROOT")) return self.root;
        if (std.mem.eql(u8, key, "LIBRARY_DIR")) return self.libraries;
        if (std.mem.eql(u8, key, "INSTALLER")) return self.installer;
        if (std.mem.eql(u8, key, "MINECRAFT_JAR")) return self.minecraft_jar;
        const sides = self.profile.data.map.get(key) orelse return error.InvalidInstallerProfile;
        const raw = sides.client orelse return error.InvalidInstallerProfile;
        if (std.mem.startsWith(u8, raw, "/")) {
            const rel = raw[1..];
            if (!mojang.isSafeRelativePath(rel)) return error.UnsafePath;
            return std.fmt.allocPrint(self.a, "{s}/{s}", .{ self.temp, rel });
        }
        return self.expand(raw, depth + 1);
    }
};

fn mainClass(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var name: std.ArrayList(u8) = .empty;
    var in_main_class = false;
    while (lines.next()) |line| {
        const field = std.mem.trimEnd(u8, line, "\r");
        if (field.len == 0) break;
        if (in_main_class) {
            if (field[0] != ' ') break;
            try name.appendSlice(a, field[1..]);
        } else if (field.len >= 11 and std.ascii.eqlIgnoreCase(field[0..11], "Main-Class:")) {
            in_main_class = true;
            try name.appendSlice(a, std.mem.trimStart(u8, field[11..], " \t"));
        }
    }
    const class = std.mem.trim(u8, name.items, " \t");
    if (class.len == 0 or class[0] == '-') return error.ProcessorMainClassMissing;
    return class;
}

fn readProcessorMainClass(a: std.mem.Allocator, io: std.Io, jar: []const u8) ![]const u8 {
    const file = try std.Io.Dir.cwd().openFile(io, jar, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var iter = try std.zip.Iterator.init(&reader);
    var filename_buf: [4096]u8 = undefined;
    while (try iter.next()) |entry| {
        const filename = try entry.getFilename(&reader, &filename_buf, .{});
        if (!std.ascii.eqlIgnoreCase(filename, "META-INF/MANIFEST.MF")) continue;
        if (entry.uncompressed_size > 1024 * 1024) return error.InvalidInstallerProfile;
        var writer: std.Io.Writer.Allocating = .init(a);
        try entry.extractTo(&reader, &writer.writer);
        return mainClass(a, writer.written());
    }
    return error.ProcessorMainClassMissing;
}

fn runProcessor(eng: *Engine, ctx: ProcessorContext, java_exe: []const u8, processor: Processor) !void {
    const io = eng.io();
    const a = ctx.a;
    var outputs: std.ArrayList(struct { path: []const u8, sha1: []const u8 }) = .empty;
    if (processor.outputs) |expected| {
        var iter = expected.map.iterator();
        while (iter.next()) |entry| {
            const path = try ctx.expand(entry.key_ptr.*, 0);
            const sha1 = try ctx.expand(entry.value_ptr.*, 0);
            try outputs.append(a, .{ .path = path, .sha1 = sha1 });
        }
    }
    if (outputs.items.len > 0) {
        for (outputs.items) |expected| {
            if (!downloader.verifyFileSha1(io, expected.path, expected.sha1, null)) break;
        } else return;
    }

    const jar = try ctx.library(processor.jar);
    var classpath: std.ArrayList(u8) = .empty;
    try classpath.appendSlice(a, jar);
    for (processor.classpath) |dependency| {
        try classpath.appendSlice(a, runner.classpath_separator);
        try classpath.appendSlice(a, try ctx.library(dependency));
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ java_exe, "-cp", classpath.items, try readProcessorMainClass(a, io, jar) });
    for (processor.args) |arg| try argv.append(a, try ctx.expand(arg, 0));
    eng.emitStage(try std.fmt.allocPrint(a, "Running installer processor {s}", .{processor.jar}));
    if (try runner.runJavaProcess(eng, argv.items, ctx.root, eng.environ_map) != 0) return error.InstallerProcessorFailed;
    for (outputs.items) |expected| {
        if (!downloader.verifyFileSha1(io, expected.path, expected.sha1, null)) return error.Sha1Mismatch;
    }
}

test "Forge installer formats, manifest continuation, and processor arguments" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const modern = try readInstallProfile(a,
        \\{"spec":1,"minecraft":"26.3","data":{"BINPATCH":{"client":"/data/client.lzma"}},
        \\ "processors":[{"sides":["server"],"jar":"a:b:1"},{"jar":"a:b:2"}]}
    );
    try std.testing.expect(!modern.processors[0].isClient());
    try std.testing.expect(modern.processors[1].isClient());
    const legacy = try readInstallProfile(a,
        \\{"install":{"path":"a:b:1","filePath":"b-1-universal.jar","minecraft":"1.12.2"},
        \\ "versionInfo":{"id":"forge","mainClass":"example.Main"}}
    );
    try std.testing.expectEqualStrings("1.12.2", legacy.install.?.minecraft);
    try std.testing.expectEqualStrings("example.Main", try mainClass(a, "Manifest-Version: 1.0\r\nMain-Class: example.\r\n Main\r\n\r\n"));
    const ctx: ProcessorContext = .{
        .a = a,
        .root = "/root",
        .libraries = "/root/libraries",
        .installer = "/temp/installer.jar",
        .temp = "/temp",
        .minecraft_jar = "/root/client.jar",
        .profile = modern,
    };
    try std.testing.expectEqualStrings("/temp/data/client.lzma", try ctx.expand("{BINPATCH}", 0));
    try std.testing.expectEqualStrings("/root/libraries/org/example/foo/1/foo-1-mapped.jar", try ctx.expand("[maven:org.example:foo:1:mapped]", 0));
    try std.testing.expectEqualStrings("--path=/root/client", try ctx.expand("--path={ROOT}/{SIDE}", 0));
    try std.testing.expectEqualStrings("{SIDE}", try ctx.expand("'{SIDE}'", 0));
    try std.testing.expectEqualStrings("example.Main", try mainClass(a, "Manifest-Version: 1.0\r\nMain-Class:\r\n example.Main\r\n\r\n"));
    try std.testing.expectEqualStrings("26.3.0.", try neoVersionPrefix(a, "26.3"));
    try std.testing.expectEqualStrings("26.1.0.", try neoVersionPrefix(a, "26.1-snapshot-1"));
    try std.testing.expectEqualStrings("21.11.", try neoVersionPrefix(a, "1.21.11"));
}

test "Forge processors skip outputs already verified by SHA-1" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "generated.jar", .data = "abc" });

    const eng = try Engine.init(allocator, .{ .root_dir = root });
    defer eng.deinit();
    const parsed = try readInstallProfile(a,
        \\{"spec":1,"processors":[{"jar":"example:missing-processor:1",
        \\ "outputs":{"{ROOT}/generated.jar":"a9993e364706816aba3e25717850c26c9cd0d89d"}}]}
    );
    const ctx: ProcessorContext = .{
        .a = a,
        .root = root,
        .libraries = root,
        .installer = "unused",
        .temp = root,
        .minecraft_jar = "unused",
        .profile = parsed,
    };
    try runProcessor(eng, ctx, "missing-java", parsed.processors[0]);
    try tmp.dir.writeFile(io, .{ .sub_path = "generated.jar", .data = "damaged" });
    try std.testing.expectError(error.FileNotFound, runProcessor(eng, ctx, "missing-java", parsed.processors[0]));
}

test "parseForgeMavenMetadata filters by exact Minecraft version and prioritizes recommended" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const xml =
        \\<metadata><versioning><versions>
        \\  <version>1.20-46.0.1</version>
        \\  <version>1.20.1-47.1.0</version>
        \\  <version>1.20.1-47.3.0</version>
        \\  <version>1.20.1-47.4.0</version>
        \\</versions></versioning></metadata>
    ;
    const versions = try parseForgeMavenMetadata(a, xml, "1.20.1", "47.3.0", "47.4.0");
    try std.testing.expectEqual(@as(usize, 3), versions.len);
    try std.testing.expectEqualStrings("47.3.0", versions[0].version);
    try std.testing.expect(versions[0].stable);
    try std.testing.expectEqualStrings("47.4.0", versions[1].version);
    try std.testing.expect(!versions[1].stable);
    try std.testing.expectEqualStrings("47.1.0", versions[2].version);
}
