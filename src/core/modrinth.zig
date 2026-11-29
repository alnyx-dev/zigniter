const std = @import("std");
const engine_mod = @import("engine.zig");
const http = @import("http.zig");
const mojang = @import("mojang.zig");
const downloader = @import("downloader.zig");
const modloaders = @import("modloaders.zig");
const instances = @import("instance.zig");

pub const API_BASE = "https://api.modrinth.com/v2";
const MANIFEST_FILE = "zigniter.mods.json";

pub const Error = error{
    ModrinthProjectNotFound,
    ModrinthVersionNotFound,
    IncompatibleModDependency,
    InvalidModrinthResponse,
    CyclicModDependency,
    UnsafeDownloadUrl,
};

pub const ProjectType = enum {
    mod,
    resourcepack,
    shader,
    modpack,

    pub fn folderName(self: ProjectType) ?[]const u8 {
        return switch (self) {
            .mod => "mods",
            .resourcepack => "resourcepacks",
            .shader => "shaderpacks",
            .modpack => null,
        };
    }
};

pub const SearchOptions = struct {
    query: []const u8 = "",
    project_type: ?ProjectType = .mod,
    game_version: ?[]const u8 = null,
    loader: ?modloaders.Kind = null,
    limit: u32 = 20,
    offset: u32 = 0,
    index: []const u8 = "relevance",
};

pub const SearchHit = struct {
    project_id: []const u8,
    slug: []const u8,
    title: []const u8,
    description: []const u8 = "",
    project_type: []const u8,
    downloads: u64 = 0,
    icon_url: ?[]const u8 = null,
    versions: []const []const u8 = &.{},
    categories: []const []const u8 = &.{},
};

pub const SearchResponse = struct {
    hits: []const SearchHit = &.{},
    offset: u32 = 0,
    limit: u32 = 20,
    total_hits: u64 = 0,
};

pub const SearchResult = struct {
    arena: std.heap.ArenaAllocator,
    response: SearchResponse,

    pub fn deinit(self: SearchResult) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub const FileHashes = struct {
    sha1: ?[]const u8 = null,
    sha512: ?[]const u8 = null,
};

pub const VersionFile = struct {
    hashes: FileHashes = .{},
    url: []const u8,
    filename: []const u8,
    primary: bool = false,
    size: u64 = 0,
};

pub const Dependency = struct {
    version_id: ?[]const u8 = null,
    project_id: ?[]const u8 = null,
    file_name: ?[]const u8 = null,
    dependency_type: []const u8,
};

pub const Version = struct {
    id: []const u8,
    project_id: []const u8,
    name: []const u8 = "",
    version_number: []const u8,
    version_type: []const u8 = "release",
    date_published: []const u8 = "",
    game_versions: []const []const u8 = &.{},
    loaders: []const []const u8 = &.{},
    files: []const VersionFile = &.{},
    dependencies: []const Dependency = &.{},
};

pub const VersionList = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Version,

    pub fn deinit(self: VersionList) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub const InstallOptions = struct {
    instance_name: []const u8,
    project: []const u8,
    version_id: ?[]const u8 = null,
    project_type: ProjectType = .mod,
    game_version: ?[]const u8 = null,
    loader: ?modloaders.Kind = null,
    include_optional: bool = false,
};

pub const InstalledMod = struct {
    project_id: []const u8,
    version_id: []const u8,
    version_number: []const u8,
    project_type: ProjectType = .mod,
    filename: []const u8,
    sha1: ?[]const u8 = null,
    sha512: ?[]const u8 = null,
    size: u64 = 0,
    dependencies: []const []const u8 = &.{},
};

pub const InstalledModList = struct {
    arena: std.heap.ArenaAllocator,
    items: []const InstalledMod,

    pub fn deinit(self: InstalledModList) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub const InstallResult = struct {
    arena: std.heap.ArenaAllocator,
    installed: []const InstalledMod,
    downloaded: usize,
    skipped: usize,

    pub fn deinit(self: InstallResult) void {
        var arena = self.arena;
        arena.deinit();
    }
};

fn appendUrlEncoded(list: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.~", c) != null) {
            try list.append(a, c);
        } else {
            try list.append(a, '%');
            try list.append(a, hex[(c >> 4) & 0x0f]);
            try list.append(a, hex[c & 0x0f]);
        }
    }
}

fn buildFacetsJson(a: std.mem.Allocator, opts: SearchOptions) !?[]u8 {
    if (opts.project_type == null and opts.game_version == null and opts.loader == null) return null;

    var w: std.Io.Writer.Allocating = .init(a);
    defer w.deinit();

    try w.writer.writeByte('[');
    var first = true;

    if (opts.project_type) |pt| {
        if (!first) try w.writer.writeByte(',');
        first = false;
        const val = try std.fmt.allocPrint(a, "project_type:{s}", .{@tagName(pt)});
        defer a.free(val);
        try w.writer.print("[{f}]", .{std.json.fmt(val, .{})});
    }
    if (opts.game_version) |gv| {
        if (gv.len > 0) {
            if (!first) try w.writer.writeByte(',');
            first = false;
            const val = try std.fmt.allocPrint(a, "versions:{s}", .{gv});
            defer a.free(val);
            try w.writer.print("[{f}]", .{std.json.fmt(val, .{})});
        }
    }
    if (opts.loader) |ldr| {
        if (!first) try w.writer.writeByte(',');
        first = false;
        const val = try std.fmt.allocPrint(a, "categories:{s}", .{@tagName(ldr)});
        defer a.free(val);
        try w.writer.print("[{f}]", .{std.json.fmt(val, .{})});
    }
    try w.writer.writeByte(']');

    if (first) return null;
    return try a.dupe(u8, w.written());
}

pub fn buildSearchUrl(a: std.mem.Allocator, opts: SearchOptions) ![]u8 {
    var url: std.ArrayList(u8) = .empty;
    errdefer url.deinit(a);

    const limit = std.math.clamp(opts.limit, 1, 100);
    const index = if (opts.index.len > 0) opts.index else "relevance";

    try url.appendSlice(a, API_BASE ++ "/search?limit=");
    var num_buf: [32]u8 = undefined;
    try url.appendSlice(a, try std.fmt.bufPrint(&num_buf, "{d}&offset={d}&index=", .{ limit, opts.offset }));
    try appendUrlEncoded(&url, a, index);

    if (opts.query.len > 0) {
        try url.appendSlice(a, "&query=");
        try appendUrlEncoded(&url, a, opts.query);
    }

    if (try buildFacetsJson(a, opts)) |facets| {
        defer a.free(facets);
        try url.appendSlice(a, "&facets=");
        try appendUrlEncoded(&url, a, facets);
    }

    return try url.toOwnedSlice(a);
}

pub fn buildProjectVersionsUrl(
    a: std.mem.Allocator,
    project: []const u8,
    game_version: ?[]const u8,
    loader: ?modloaders.Kind,
) ![]u8 {
    var url: std.ArrayList(u8) = .empty;
    errdefer url.deinit(a);

    try url.appendSlice(a, API_BASE ++ "/project/");
    try appendUrlEncoded(&url, a, project);
    try url.appendSlice(a, "/version");

    var has_query = false;
    if (loader) |ldr| {
        try url.appendSlice(a, "?loaders=");
        has_query = true;
        var w: std.Io.Writer.Allocating = .init(a);
        defer w.deinit();
        try w.writer.print("[{f}]", .{std.json.fmt(@tagName(ldr), .{})});
        try appendUrlEncoded(&url, a, w.written());
    }
    if (game_version) |gv| {
        if (gv.len > 0) {
            try url.appendSlice(a, if (has_query) "&game_versions=" else "?game_versions=");
            var w: std.Io.Writer.Allocating = .init(a);
            defer w.deinit();
            try w.writer.print("[{f}]", .{std.json.fmt(gv, .{})});
            try appendUrlEncoded(&url, a, w.written());
        }
    }

    return try url.toOwnedSlice(a);
}

fn fetchModrinthJson(
    a: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
    not_found_err: anyerror,
) ![]u8 {
    return http.fetchBytesWithCancel(a, io, url, cancel_flag) catch |err| switch (err) {
        http.HttpError.NotRetryableStatus => return not_found_err,
        else => return err,
    };
}

pub fn search(eng: *engine_mod.Engine, opts: SearchOptions) !SearchResult {
    eng.resetCancel();
    var result: SearchResult = .{ .arena = .init(eng.allocator), .response = .{} };
    errdefer result.deinit();

    const a = result.arena.allocator();
    const url = try buildSearchUrl(a, opts);
    const raw = try fetchModrinthJson(a, eng.io(), url, &eng.cancelled, Error.ModrinthProjectNotFound);
    result.response = std.json.parseFromSliceLeaky(SearchResponse, a, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return Error.InvalidModrinthResponse,
    };
    return result;
}

pub fn listVersions(
    eng: *engine_mod.Engine,
    project: []const u8,
    game_version: ?[]const u8,
    loader: ?modloaders.Kind,
) !VersionList {
    if (project.len == 0) return Error.ModrinthProjectNotFound;
    eng.resetCancel();
    var result: VersionList = .{ .arena = .init(eng.allocator), .items = &.{} };
    errdefer result.deinit();

    const a = result.arena.allocator();
    const url = try buildProjectVersionsUrl(a, project, game_version, loader);
    const raw = try fetchModrinthJson(a, eng.io(), url, &eng.cancelled, Error.ModrinthProjectNotFound);
    result.items = std.json.parseFromSliceLeaky([]const Version, a, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return Error.InvalidModrinthResponse,
    };
    return result;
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

pub fn pickPrimaryFile(ver: Version) !VersionFile {
    if (ver.files.len == 0) return Error.InvalidModrinthResponse;
    var chosen = ver.files[0];
    for (ver.files) |f| {
        if (f.primary) {
            chosen = f;
            break;
        }
    }
    if (!mojang.isSafeVersionId(chosen.filename)) return mojang.Error.UnsafePath;
    if (!std.ascii.startsWithIgnoreCase(chosen.url, "https://") and !isLoopbackHttpUrl(chosen.url)) {
        return Error.UnsafeDownloadUrl;
    }
    if (chosen.hashes.sha1 == null and chosen.hashes.sha512 == null) {
        return Error.InvalidModrinthResponse;
    }
    return chosen;
}

pub fn selectPreferredVersion(versions: []const Version, pinned_version_id: ?[]const u8) !Version {
    if (versions.len == 0) return Error.ModrinthVersionNotFound;
    if (pinned_version_id) |vid| {
        for (versions) |v| {
            if (std.mem.eql(u8, v.id, vid) or std.mem.eql(u8, v.version_number, vid)) {
                return v;
            }
        }
        return Error.ModrinthVersionNotFound;
    }
    for (versions) |v| {
        if (std.mem.eql(u8, v.version_type, "release")) return v;
    }
    return versions[0];
}

fn stringSliceContains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn isVersionCompatible(ver: Version, game_version: ?[]const u8, loader: ?modloaders.Kind, is_mod: bool) bool {
    if (game_version) |gv| {
        if (ver.game_versions.len > 0 and !stringSliceContains(ver.game_versions, gv)) return false;
    }
    if (is_mod) {
        if (loader) |ldr| {
            if (ver.loaders.len > 0 and !stringSliceContains(ver.loaders, @tagName(ldr))) return false;
        }
    }
    return true;
}

pub fn resolveInstanceGameVersion(
    a: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    cfg: instances.Config,
) ![]const u8 {
    var current = cfg.version_id;
    var depth: usize = 0;
    while (depth < 16) : (depth += 1) {
        if (!mojang.isSafeVersionId(current)) return mojang.Error.UnsafePath;
        const path = try std.fmt.allocPrint(a, "{s}/versions/{s}/{s}.json", .{ root_dir, current, current });
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return current,
            else => return err,
        };
        const meta = std.json.parseFromSliceLeaky(mojang.VersionMeta, a, raw, .{
            .ignore_unknown_fields = true,
        }) catch return current;
        current = meta.inheritsFrom orelse return meta.id;
    }
    return mojang.Error.VersionInheritanceTooDeep;
}

fn manifestPath(a: std.mem.Allocator, root_dir: []const u8, instance_name: []const u8) ![]u8 {
    const dir = try instances.directory(a, root_dir, instance_name);
    defer a.free(dir);
    return try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, MANIFEST_FILE });
}

pub fn loadInstalledMods(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    instance_name: []const u8,
) !InstalledModList {
    var result: InstalledModList = .{ .arena = .init(allocator), .items = &.{} };
    errdefer result.deinit();

    const a = result.arena.allocator();
    const path = try manifestPath(a, root_dir, instance_name);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return result,
        else => return err,
    };
    result.items = std.json.parseFromSliceLeaky([]const InstalledMod, a, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return Error.InvalidModrinthResponse,
    };
    return result;
}

pub fn saveInstalledMods(
    a: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    instance_name: []const u8,
    items: []const InstalledMod,
) !void {
    const path = try manifestPath(a, root_dir, instance_name);
    defer a.free(path);
    const raw = try std.json.Stringify.valueAlloc(a, items, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = false,
    });
    defer a.free(raw);
    try http.writeFileAtomic(a, io, path, raw);
}

const FetchFn = *const fn (
    ctx: *anyopaque,
    a: std.mem.Allocator,
    url: []const u8,
) anyerror![]u8;

const ResolverContext = struct {
    a: std.mem.Allocator,
    fetch_ctx: *anyopaque,
    fetch_fn: FetchFn,
    game_version: []const u8,
    loader: ?modloaders.Kind,
    project_type: ProjectType,
    include_optional: bool,
    resolved: std.ArrayList(ResolvedEntry) = .empty,
    by_project: std.StringHashMapUnmanaged(usize) = .empty,
    in_stack: std.StringHashMapUnmanaged(void) = .empty,
    incompatible: std.StringHashMapUnmanaged(void) = .empty,
};

const ResolvedEntry = struct {
    version: Version,
    file: VersionFile,
    deps: []const []const u8,
};

fn fetchProjectVersionById(ctx: *ResolverContext, version_id: []const u8) !Version {
    var url_buf: std.ArrayList(u8) = .empty;
    try url_buf.appendSlice(ctx.a, API_BASE ++ "/version/");
    try appendUrlEncoded(&url_buf, ctx.a, version_id);
    const raw = try ctx.fetch_fn(ctx.fetch_ctx, ctx.a, url_buf.items);
    return std.json.parseFromSliceLeaky(Version, ctx.a, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return Error.InvalidModrinthResponse,
    };
}

fn fetchCompatibleVersions(ctx: *ResolverContext, project: []const u8) ![]const Version {
    const loader_filter: ?modloaders.Kind = if (ctx.project_type == .mod) ctx.loader else null;
    const url = try buildProjectVersionsUrl(ctx.a, project, ctx.game_version, loader_filter);
    const raw = try ctx.fetch_fn(ctx.fetch_ctx, ctx.a, url);
    return std.json.parseFromSliceLeaky([]const Version, ctx.a, raw, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return Error.InvalidModrinthResponse,
    };
}

fn resolveProjectRecursive(
    ctx: *ResolverContext,
    project_or_slug: []const u8,
    pinned_version_id: ?[]const u8,
) ![]const u8 {
    if (ctx.incompatible.contains(project_or_slug)) {
        return Error.IncompatibleModDependency;
    }

    if (ctx.by_project.get(project_or_slug)) |idx| {
        const already = ctx.resolved.items[idx].version;
        if (pinned_version_id) |vid| {
            if (!std.mem.eql(u8, already.id, vid) and !std.mem.eql(u8, already.version_number, vid)) {
                return Error.IncompatibleModDependency;
            }
        }
        return already.project_id;
    }

    const ver: Version = if (pinned_version_id) |vid| blk: {
        const v = try fetchProjectVersionById(ctx, vid);
        if (!isVersionCompatible(v, ctx.game_version, ctx.loader, ctx.project_type == .mod)) {
            return Error.ModrinthVersionNotFound;
        }
        break :blk v;
    } else blk: {
        const versions = try fetchCompatibleVersions(ctx, project_or_slug);
        break :blk try selectPreferredVersion(versions, null);
    };

    if (ctx.incompatible.contains(ver.project_id)) {
        return Error.IncompatibleModDependency;
    }
    if (ctx.by_project.get(ver.project_id)) |idx| {
        const already = ctx.resolved.items[idx].version;
        if (pinned_version_id) |vid| {
            if (!std.mem.eql(u8, already.id, vid) and !std.mem.eql(u8, already.version_number, vid)) {
                return Error.IncompatibleModDependency;
            }
        }
        return ver.project_id;
    }
    if (ctx.in_stack.contains(ver.project_id)) {
        return Error.CyclicModDependency;
    }

    const file = try pickPrimaryFile(ver);
    try ctx.in_stack.put(ctx.a, ver.project_id, {});
    defer _ = ctx.in_stack.remove(ver.project_id);

    for (ver.dependencies) |dep| {
        if (std.mem.eql(u8, dep.dependency_type, "incompatible")) {
            if (dep.project_id) |pid| {
                if (ctx.by_project.contains(pid) or ctx.in_stack.contains(pid)) {
                    return Error.IncompatibleModDependency;
                }
                try ctx.incompatible.put(ctx.a, pid, {});
            }
        }
    }

    var dep_ids: std.ArrayList([]const u8) = .empty;
    for (ver.dependencies) |dep| {
        if (std.mem.eql(u8, dep.dependency_type, "required") or
            (ctx.include_optional and std.mem.eql(u8, dep.dependency_type, "optional")))
        {
            if (dep.project_id) |pid| {
                const resolved_pid = try resolveProjectRecursive(ctx, pid, dep.version_id);
                try dep_ids.append(ctx.a, resolved_pid);
            } else if (dep.version_id) |vid| {
                const dep_ver = try fetchProjectVersionById(ctx, vid);
                const resolved_pid = try resolveProjectRecursive(ctx, dep_ver.project_id, dep_ver.id);
                try dep_ids.append(ctx.a, resolved_pid);
            }
        }
    }

    const idx = ctx.resolved.items.len;
    try ctx.resolved.append(ctx.a, .{
        .version = ver,
        .file = file,
        .deps = dep_ids.items,
    });
    try ctx.by_project.put(ctx.a, ver.project_id, idx);
    if (!std.mem.eql(u8, project_or_slug, ver.project_id)) {
        try ctx.by_project.put(ctx.a, project_or_slug, idx);
    }
    return ver.project_id;
}

const EngineFetchCtx = struct {
    eng: *engine_mod.Engine,
};

fn engineFetch(raw_ctx: *anyopaque, a: std.mem.Allocator, url: []const u8) ![]u8 {
    const ctx: *EngineFetchCtx = @ptrCast(@alignCast(raw_ctx));
    return try fetchModrinthJson(a, ctx.eng.io(), url, &ctx.eng.cancelled, Error.ModrinthProjectNotFound);
}

pub fn installProject(eng: *engine_mod.Engine, opts: InstallOptions) !InstallResult {
    if (opts.project.len == 0) return Error.ModrinthProjectNotFound;
    const subdir = opts.project_type.folderName() orelse return Error.InvalidModrinthResponse;

    eng.resetCancel();
    const io = eng.io();

    var result: InstallResult = .{
        .arena = .init(eng.allocator),
        .installed = &.{},
        .downloaded = 0,
        .skipped = 0,
    };
    errdefer result.deinit();
    const a = result.arena.allocator();

    const cfg = try eng.loadInstance(opts.instance_name);
    defer cfg.deinit();

    const inst_dir = try instances.directory(a, eng.root_dir, opts.instance_name);
    const game_version = if (opts.game_version) |gv| gv else try resolveInstanceGameVersion(a, io, eng.root_dir, cfg.value);
    const loader: ?modloaders.Kind = opts.loader orelse if (cfg.value.modloader) |ml| ml.type else null;

    eng.emitStage("Resolving Modrinth project and dependencies");

    var fctx: EngineFetchCtx = .{ .eng = eng };
    var rctx: ResolverContext = .{
        .a = a,
        .fetch_ctx = &fctx,
        .fetch_fn = engineFetch,
        .game_version = game_version,
        .loader = loader,
        .project_type = opts.project_type,
        .include_optional = opts.include_optional,
    };
    _ = try resolveProjectRecursive(&rctx, opts.project, opts.version_id);

    if (eng.isCancelled()) return error.Canceled;

    var tasks: std.ArrayList(downloader.Task) = .empty;
    var new_entries: std.ArrayList(InstalledMod) = .empty;
    var seen_paths: std.StringHashMapUnmanaged(void) = .empty;

    for (rctx.resolved.items) |entry| {
        const dest = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ inst_dir, subdir, entry.file.filename });
        const gop = try seen_paths.getOrPut(a, dest);
        if (!gop.found_existing) {
            try tasks.append(a, .{
                .url = entry.file.url,
                .dest_path = dest,
                .sha1 = entry.file.hashes.sha1,
                .sha512 = entry.file.hashes.sha512,
                .size = entry.file.size,
            });
        }

        try new_entries.append(a, .{
            .project_id = entry.version.project_id,
            .version_id = entry.version.id,
            .version_number = entry.version.version_number,
            .project_type = opts.project_type,
            .filename = entry.file.filename,
            .sha1 = entry.file.hashes.sha1,
            .sha512 = entry.file.hashes.sha512,
            .size = entry.file.size,
            .dependencies = entry.deps,
        });
    }

    var stage_buf: [160]u8 = undefined;
    const msg = try std.fmt.bufPrint(&stage_buf, "Downloading {d} Modrinth file(s)", .{tasks.items.len});
    eng.emitStage(msg);

    const dl_stats = try downloader.downloadAll(eng.allocator, io, tasks.items, .{
        .concurrency = eng.max_concurrent_downloads,
        .on_progress = engine_mod.Engine.onDownloadProgress,
        .on_failure = engine_mod.Engine.onDownloadFailure,
        .userdata = eng,
        .cancel_flag = &eng.cancelled,
    });

    const existing = try loadInstalledMods(eng.allocator, io, eng.root_dir, opts.instance_name);
    defer existing.deinit();

    var merged: std.ArrayList(InstalledMod) = .empty;
    for (existing.items) |old_item| {
        var replaced = false;
        for (new_entries.items) |new_item| {
            if (std.mem.eql(u8, old_item.project_id, new_item.project_id) or
                (old_item.project_type == new_item.project_type and std.mem.eql(u8, old_item.filename, new_item.filename)))
            {
                replaced = true;
                // Remove obsolete jar if version changed filename
                if (old_item.project_type == new_item.project_type and !std.mem.eql(u8, old_item.filename, new_item.filename)) {
                    if (old_item.project_type.folderName()) |old_sub| {
                        const old_path = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ inst_dir, old_sub, old_item.filename });
                        std.Io.Dir.cwd().deleteFile(io, old_path) catch {};
                    }
                }
                break;
            }
        }
        if (!replaced) {
            try merged.append(a, .{
                .project_id = try a.dupe(u8, old_item.project_id),
                .version_id = try a.dupe(u8, old_item.version_id),
                .version_number = try a.dupe(u8, old_item.version_number),
                .project_type = old_item.project_type,
                .filename = try a.dupe(u8, old_item.filename),
                .sha1 = if (old_item.sha1) |s| try a.dupe(u8, s) else null,
                .sha512 = if (old_item.sha512) |s| try a.dupe(u8, s) else null,
                .size = old_item.size,
                .dependencies = blk: {
                    const ds = try a.alloc([]const u8, old_item.dependencies.len);
                    for (old_item.dependencies, ds) |d_src, *d_dst| d_dst.* = try a.dupe(u8, d_src);
                    break :blk ds;
                },
            });
        }
    }
    try merged.appendSlice(a, new_entries.items);
    try saveInstalledMods(a, io, eng.root_dir, opts.instance_name, merged.items);

    result.installed = new_entries.items;
    result.downloaded = dl_stats.downloaded;
    result.skipped = dl_stats.skipped;
    return result;
}

pub fn removeInstalledMod(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    instance_name: []const u8,
    target: []const u8,
) !void {
    if (target.len == 0) return Error.ModrinthProjectNotFound;

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = try instances.load(a, io, try instances.directory(a, root_dir, instance_name));
    defer cfg.deinit();
    const inst_dir = try instances.directory(a, root_dir, instance_name);

    const existing = try loadInstalledMods(allocator, io, root_dir, instance_name);
    defer existing.deinit();

    var kept: std.ArrayList(InstalledMod) = .empty;
    var removed_any = false;

    for (existing.items) |item| {
        if (std.mem.eql(u8, item.project_id, target) or std.mem.eql(u8, item.filename, target)) {
            removed_any = true;
            if (item.project_type.folderName()) |sub| {
                const file_path = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ inst_dir, sub, item.filename });
                std.Io.Dir.cwd().deleteFile(io, file_path) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            }
        } else {
            try kept.append(a, item);
        }
    }

    if (!removed_any) return error.FileNotFound;
    try saveInstalledMods(a, io, root_dir, instance_name, kept.items);
}

test "buildSearchUrl and buildProjectVersionsUrl encode queries and facets" {
    const a = std.testing.allocator;
    const url1 = try buildSearchUrl(a, .{
        .query = "sodium fabric",
        .project_type = .mod,
        .game_version = "1.21.1",
        .loader = .fabric,
        .limit = 10,
        .offset = 20,
    });
    defer a.free(url1);
    try std.testing.expect(std.mem.indexOf(u8, url1, "query=sodium%20fabric") != null);
    try std.testing.expect(std.mem.indexOf(u8, url1, "limit=10&offset=20") != null);
    try std.testing.expect(std.mem.indexOf(u8, url1, "project_type%3Amod") != null);
    try std.testing.expect(std.mem.indexOf(u8, url1, "versions%3A1.21.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, url1, "categories%3Afabric") != null);

    const url2 = try buildProjectVersionsUrl(a, "fabric-api", "1.21.1", .fabric);
    defer a.free(url2);
    try std.testing.expect(std.mem.startsWith(u8, url2, API_BASE ++ "/project/fabric-api/version?loaders="));
    try std.testing.expect(std.mem.indexOf(u8, url2, "&game_versions=") != null);
}

test "dependency resolver handles transitive required, optional, cycles and incompatibilities" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const MockState = struct {
        mode: enum { normal, cycle, incompatible } = .normal,

        fn fetch(raw_ctx: *anyopaque, alloc: std.mem.Allocator, url: []const u8) ![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            if (std.mem.indexOf(u8, url, "/project/main-mod/version") != null or std.mem.indexOf(u8, url, "/project/main-id/version") != null) {
                const dep_block = switch (self.mode) {
                    .normal =>
                    \\[{"project_id":"lib-a","dependency_type":"required"},{"project_id":"opt-b","dependency_type":"optional"}]
                    ,
                    .cycle =>
                    \\[{"project_id":"lib-a","dependency_type":"required"}]
                    ,
                    .incompatible =>
                    \\[{"project_id":"lib-a","dependency_type":"required"},{"project_id":"bad-c","dependency_type":"incompatible"}]
                    ,
                };
                return try std.fmt.allocPrint(alloc,
                    \\[{{"id":"v-main","project_id":"main-id","version_number":"1.0.0","version_type":"release",
                    \\"game_versions":["1.21.1"],"loaders":["fabric"],
                    \\"files":[{{"url":"https://cdn.modrinth.com/main.jar","filename":"main.jar","primary":true,"size":10,"hashes":{{"sha1":"0000000000000000000000000000000000000000"}}}}],
                    \\"dependencies":{s}}}]
                , .{dep_block});
            }
            if (std.mem.indexOf(u8, url, "/project/lib-a/version") != null) {
                const deps = switch (self.mode) {
                    .cycle => "[{\"project_id\":\"main-id\",\"dependency_type\":\"required\"}]",
                    .incompatible => "[{\"project_id\":\"bad-c\",\"dependency_type\":\"required\"}]",
                    .normal => "[]",
                };
                return try std.fmt.allocPrint(alloc,
                    \\[{{"id":"v-lib","project_id":"lib-a","version_number":"2.0.0","version_type":"release",
                    \\"game_versions":["1.21.1"],"loaders":["fabric"],
                    \\"files":[{{"url":"https://cdn.modrinth.com/lib.jar","filename":"lib.jar","primary":true,"size":20,"hashes":{{"sha1":"1111111111111111111111111111111111111111"}}}}],
                    \\"dependencies":{s}}}]
                , .{deps});
            }
            if (std.mem.indexOf(u8, url, "/project/opt-b/version") != null) {
                return try alloc.dupe(u8,
                    \\[{"id":"v-opt","project_id":"opt-b","version_number":"3.0.0","version_type":"beta",
                    \\"game_versions":["1.21.1"],"loaders":["fabric"],
                    \\"files":[{"url":"https://cdn.modrinth.com/opt.jar","filename":"opt.jar","primary":true,"size":30,"hashes":{"sha1":"2222222222222222222222222222222222222222"}}],
                    \\"dependencies":[]}]
                );
            }
            if (std.mem.indexOf(u8, url, "/project/bad-c/version") != null) {
                return try alloc.dupe(u8,
                    \\[{"id":"v-bad","project_id":"bad-c","version_number":"1.0.0","version_type":"release",
                    \\"game_versions":["1.21.1"],"loaders":["fabric"],
                    \\"files":[{"url":"https://cdn.modrinth.com/bad.jar","filename":"bad.jar","primary":true,"size":5,"hashes":{"sha1":"3333333333333333333333333333333333333333"}}],
                    \\"dependencies":[]}]
                );
            }
            return Error.ModrinthProjectNotFound;
        }
    };

    var mock: MockState = .{ .mode = .normal };
    var ctx: ResolverContext = .{
        .a = a,
        .fetch_ctx = &mock,
        .fetch_fn = MockState.fetch,
        .game_version = "1.21.1",
        .loader = .fabric,
        .project_type = .mod,
        .include_optional = false,
    };
    _ = try resolveProjectRecursive(&ctx, "main-mod", null);
    try std.testing.expectEqual(@as(usize, 2), ctx.resolved.items.len);
    try std.testing.expectEqualStrings("lib.jar", ctx.resolved.items[0].file.filename);
    try std.testing.expectEqualStrings("main.jar", ctx.resolved.items[1].file.filename);

    var ctx_opt: ResolverContext = .{
        .a = a,
        .fetch_ctx = &mock,
        .fetch_fn = MockState.fetch,
        .game_version = "1.21.1",
        .loader = .fabric,
        .project_type = .mod,
        .include_optional = true,
    };
    _ = try resolveProjectRecursive(&ctx_opt, "main-mod", null);
    try std.testing.expectEqual(@as(usize, 3), ctx_opt.resolved.items.len);

    mock.mode = .cycle;
    var ctx_cycle: ResolverContext = .{
        .a = a,
        .fetch_ctx = &mock,
        .fetch_fn = MockState.fetch,
        .game_version = "1.21.1",
        .loader = .fabric,
        .project_type = .mod,
        .include_optional = false,
    };
    try std.testing.expectError(Error.CyclicModDependency, resolveProjectRecursive(&ctx_cycle, "main-mod", null));

    mock.mode = .incompatible;
    var ctx_inc: ResolverContext = .{
        .a = a,
        .fetch_ctx = &mock,
        .fetch_fn = MockState.fetch,
        .game_version = "1.21.1",
        .loader = .fabric,
        .project_type = .mod,
        .include_optional = false,
    };
    try std.testing.expectError(Error.IncompatibleModDependency, resolveProjectRecursive(&ctx_inc, "main-mod", null));
}

test "installed mods manifest round-trips and removes files cleanly" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    const inst_dir = try instances.directory(a, root, "ModTest");
    defer a.free(inst_dir);
    try instances.save(a, io, inst_dir, .{ .name = "ModTest", .version_id = "1.21.1" });

    try tmp.dir.createDirPath(io, "instances/ModTest/mods");
    try tmp.dir.writeFile(io, .{ .sub_path = "instances/ModTest/mods/sodium.jar", .data = "jar" });

    const items = [_]InstalledMod{.{
        .project_id = "AANobbMI",
        .version_id = "v1",
        .version_number = "0.6.0",
        .project_type = .mod,
        .filename = "sodium.jar",
        .size = 3,
    }};
    try saveInstalledMods(a, io, root, "ModTest", &items);

    const loaded = try loadInstalledMods(a, io, root, "ModTest");
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1), loaded.items.len);
    try std.testing.expectEqualStrings("sodium.jar", loaded.items[0].filename);

    try removeInstalledMod(a, io, root, "ModTest", "AANobbMI");
    const after = try loadInstalledMods(a, io, root, "ModTest");
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 0), after.items.len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, "instances/ModTest/mods/sodium.jar", .{}));
    try std.testing.expectError(error.FileNotFound, removeInstalledMod(a, io, root, "ModTest", "missing"));
}
