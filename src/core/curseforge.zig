const std = @import("std");
const engine = @import("engine.zig");
const http = @import("http.zig");
const mojang = @import("mojang.zig");
const downloader = @import("downloader.zig");
const modloaders = @import("modloaders.zig");
const instances = @import("instance.zig");
const pack = @import("pack.zig");

const api_base = "https://api.curseforge.com/v1";
const minecraft_game_id = 432;

pub const ProjectType = enum(u32) {
    mod = 6,
    modpack = 4471,
    resourcepack = 12,
    shader = 6552,

    fn folder(self: ProjectType) ?[]const u8 {
        return switch (self) {
            .mod => "mods",
            .resourcepack => "resourcepacks",
            .shader => "shaderpacks",
            .modpack => null,
        };
    }
};

pub const SearchOptions = struct {
    api_key: ?[]const u8 = null,
    query: []const u8 = "",
    project_type: ?ProjectType = .mod,
    game_version: ?[]const u8 = null,
    loader: ?modloaders.Kind = null,
    limit: u32 = 20,
    offset: u32 = 0,
};

pub const Project = struct {
    id: u32,
    gameId: u32,
    name: []const u8,
    slug: []const u8,
    summary: []const u8 = "",
    downloadCount: u64 = 0,
    classId: ?u32 = null,
    links: struct { websiteUrl: ?[]const u8 = null } = .{},
    allowModDistribution: ?bool = null,
};

pub const SearchResponse = struct {
    data: []const Project,
    pagination: struct {
        index: u32,
        pageSize: u32,
        resultCount: u32,
        totalCount: u32,
    },
};

pub const SearchResult = struct {
    arena: std.heap.ArenaAllocator,
    response: SearchResponse,

    pub fn deinit(self: SearchResult) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub const ImportOptions = struct {
    archive_path: []const u8,
    api_key: ?[]const u8 = null,
    instance_name: ?[]const u8 = null,
    include_optional: bool = true,
    ram_mb: ?u32 = null,
    account_name: ?[]const u8 = null,
    overwrite: bool = false,
};

pub const ManualFile = struct {
    project_id: u32,
    file_id: u32,
    filename: ?[]const u8 = null,
    destination: []const u8,
    destination_kind: enum { file, folder },
    website_url: []const u8,
    sha1: ?[]const u8 = null,
    size: ?u64 = null,
};

pub const ImportResponse = struct {
    status: enum { imported, manual_download_required },
    instance_name: []const u8,
    minecraft_version: []const u8,
    version_id: ?[]const u8 = null,
    loader: ?instances.Modloader = null,
    files_downloaded: usize = 0,
    files_skipped: usize = 0,
    overrides_copied: usize = 0,
    manual_files: []const ManualFile = &.{},
};

pub const ImportResult = struct {
    arena: std.heap.ArenaAllocator,
    response: ImportResponse,

    pub fn deinit(self: ImportResult) void {
        var arena = self.arena;
        arena.deinit();
    }
};

const FileRef = struct { projectID: u32, fileID: u32, required: bool = true };
const Manifest = struct {
    manifestType: []const u8,
    manifestVersion: u32,
    name: []const u8,
    version: []const u8 = "",
    projectID: ?u32 = null,
    overrides: []const u8 = "overrides",
    minecraft: struct {
        version: []const u8,
        modLoaders: []const struct { id: []const u8, primary: bool = false } = &.{},
    },
    files: []const FileRef,
};
const File = struct {
    id: u32,
    modId: u32,
    gameId: u32,
    fileName: []const u8,
    isAvailable: bool,
    downloadUrl: ?[]const u8 = null,
    fileLength: u64,
    hashes: []const struct { algo: u32, value: []const u8 },
};

fn parseJson(comptime T: type, a: std.mem.Allocator, raw: []const u8, invalid: anyerror) !T {
    return std.json.parseFromSliceLeaky(T, a, raw, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return invalid,
    };
}

fn apiKey(eng: *engine.Engine, explicit: ?[]const u8) ![]const u8 {
    const key = explicit orelse (if (eng.environ_map) |env| env.get("CURSEFORGE_API_KEY") else null) orelse
        return error.CurseForgeApiKeyRequired;
    if (key.len == 0) return error.CurseForgeApiKeyRequired;
    for (key) |c| {
        if (c < 0x21 or c > 0x7e) return error.InvalidCurseForgeApiKey;
    }
    return key;
}

fn request(eng: *engine.Engine, a: std.mem.Allocator, key: []const u8, path: []const u8, body: ?[]const u8) anyerror!http.HttpResponse {
    const url = try std.fmt.allocPrint(a, "{s}{s}", .{ api_base, path });
    defer a.free(url);
    const headers: []const std.http.Header = &.{
        .{ .name = "x-api-key", .value = key },
        .{ .name = "accept", .value = "application/json" },
    };
    return if (body) |json|
        http.postJsonWithCancel(a, eng.io(), url, json, headers, &eng.cancelled)
    else
        http.getWithHeadersWithCancel(a, eng.io(), url, headers, &eng.cancelled);
}

fn fetch(comptime T: type, eng: *engine.Engine, a: std.mem.Allocator, transport: *const @TypeOf(request), key: []const u8, path: []const u8, body: ?[]const u8) !T {
    const response = try transport(eng, eng.allocator, key, path, body);
    defer response.deinit(eng.allocator);
    switch (response.status) {
        .ok => return parseJson(T, a, response.body, error.InvalidCurseForgeResponse),
        .unauthorized, .forbidden => return error.CurseForgeApiAccessDenied,
        .too_many_requests => return error.CurseForgeRateLimited,
        .not_found => return error.CurseForgeNotFound,
        else => return error.CurseForgeRequestFailed,
    }
}

fn appendQuery(writer: *std.Io.Writer, name: []const u8, value: []const u8) !void {
    try writer.print("&{s}=", .{name});
    const hex = "0123456789ABCDEF";
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.~", c) != null) {
            try writer.writeByte(c);
        } else {
            try writer.writeAll(&.{ '%', hex[c >> 4], hex[c & 15] });
        }
    }
}

fn searchPath(a: std.mem.Allocator, opts: SearchOptions) ![]u8 {
    if (opts.limit == 0 or opts.limit > 50 or opts.offset > 10_000 - opts.limit or
        (opts.loader != null and (opts.game_version == null or opts.game_version.?.len == 0))) return error.InvalidCurseForgeSearch;
    var buffer: std.Io.Writer.Allocating = .init(a);
    defer buffer.deinit();
    const writer = &buffer.writer;
    try writer.print("/mods/search?gameId={d}&pageSize={d}&index={d}", .{ minecraft_game_id, opts.limit, opts.offset });
    if (opts.project_type) |kind| try writer.print("&classId={d}", .{@backingInt(kind)});
    if (opts.query.len != 0) try appendQuery(writer, "searchFilter", opts.query);
    if (opts.game_version) |version| try appendQuery(writer, "gameVersion", version);
    if (opts.loader) |loader| {
        const id: u8 = switch (loader) {
            .forge => 1,
            .fabric => 4,
            .quilt => 5,
            .neoforge => 6,
        };
        try writer.print("&modLoaderType={d}", .{id});
    }
    return buffer.toOwnedSlice();
}

pub fn search(eng: *engine.Engine, opts: SearchOptions) !SearchResult {
    eng.resetCancel();
    const key = try apiKey(eng, opts.api_key);
    var arena = std.heap.ArenaAllocator.init(eng.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const path = try searchPath(a, opts);
    const response = try fetch(SearchResponse, eng, a, request, key, path, null);
    return .{ .arena = arena, .response = response };
}

fn loaderSpec(manifest: Manifest) !?pack.LoaderSpec {
    const loaders = manifest.minecraft.modLoaders;
    if (loaders.len == 0) return null;
    var selected: ?[]const u8 = null;
    for (loaders) |loader| {
        if (!loader.primary) continue;
        if (selected != null) return error.InvalidCurseForgeManifest;
        selected = loader.id;
    }
    if (selected == null and loaders.len != 1) return error.InvalidCurseForgeManifest;
    const id = selected orelse loaders[0].id;
    const separator = std.mem.indexOfScalar(u8, id, '-') orelse return error.InvalidCurseForgeManifest;
    const version = id[separator + 1 ..];
    if (!mojang.isSafeVersionId(version)) return error.UnsafePath;
    const kind = std.meta.stringToEnum(modloaders.Kind, id[0..separator]) orelse return error.UnsupportedCurseForgeLoader;
    return .{ .kind = kind, .version = version };
}

fn fetchBatch(
    comptime T: type,
    eng: *engine.Engine,
    a: std.mem.Allocator,
    transport: *const @TypeOf(request),
    key: []const u8,
    ids: []const u32,
) !std.AutoHashMapUnmanaged(u32, T) {
    var entries: std.AutoHashMapUnmanaged(u32, T) = .empty;
    var offset: usize = 0;
    while (offset < ids.len) {
        const end = @min(offset + 50, ids.len);
        const batch = ids[offset..end];
        const body = if (T == Project)
            try std.json.Stringify.valueAlloc(eng.allocator, .{ .modIds = batch }, .{})
        else
            try std.json.Stringify.valueAlloc(eng.allocator, .{ .fileIds = batch }, .{});
        defer eng.allocator.free(body);
        const response = fetch(struct { data: []const T }, eng, a, transport, key, if (T == Project) "/mods" else "/mods/files", body) catch |err| switch (err) {
            error.CurseForgeNotFound => {
                offset = end;
                continue;
            },
            else => return err,
        };
        for (response.data) |item| {
            if (item.gameId != minecraft_game_id) return error.InvalidCurseForgeResponse;
            try entries.put(a, item.id, item);
        }
        offset = end;
    }
    return entries;
}

fn fileSha1(file: File) ![]const u8 {
    for (file.hashes) |hash| {
        if (hash.algo != 1) continue;
        if (hash.value.len != 40) break;
        for (hash.value) |c| {
            if (!std.ascii.isHex(c)) return error.InvalidCurseForgeHash;
        }
        return hash.value;
    }
    return error.InvalidCurseForgeHash;
}

fn websiteFileUrl(a: std.mem.Allocator, project: ?Project, project_id: u32, file_id: u32) ![]const u8 {
    if (project) |info| {
        if (info.links.websiteUrl) |website| {
            if (std.mem.startsWith(u8, website, "https://www.curseforge.com/minecraft/")) {
                return std.fmt.allocPrint(a, "{s}/files/{d}", .{ std.mem.trimEnd(u8, website, "/"), file_id });
            }
        }
    }
    return std.fmt.allocPrint(a, "https://www.curseforge.com/projects/{d}", .{project_id});
}

const ManualCopy = struct {
    source: []const u8,
    relative: []const u8,
};

const content_folders = [_][]const u8{ "mods", "resourcepacks", "shaderpacks" };

fn findManualCopy(a: std.mem.Allocator, io: std.Io, staging: []const u8, file: ?File) !?ManualCopy {
    const cwd = std.Io.Dir.cwd();
    var selected: ?ManualCopy = null;
    for (content_folders) |folder| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ staging, folder });
        const dir = cwd.openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io);
        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file or !mojang.isSafeVersionId(entry.name)) continue;
            const source = try std.fmt.allocPrint(a, "{s}/{s}", .{ path, entry.name });
            if (file) |info| {
                if (!std.mem.eql(u8, info.fileName, entry.name) or
                    !downloader.verifyFileHashes(io, source, try fileSha1(info), null, info.fileLength)) continue;
            }
            if (selected != null) return error.CurseForgeMultipleManualFiles;
            selected = .{
                .source = source,
                .relative = try std.fmt.allocPrint(a, "{s}/{s}", .{ folder, entry.name }),
            };
        }
    }
    return selected;
}

pub fn importModpack(eng: *engine.Engine, opts: ImportOptions) !ImportResult {
    return importWithTransport(eng, opts, request);
}

fn importWithTransport(eng: *engine.Engine, opts: ImportOptions, transport: *const @TypeOf(request)) !ImportResult {
    eng.resetCancel();
    var arena = std.heap.ArenaAllocator.init(eng.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const io = eng.io();
    eng.emitStage("Reading CurseForge manifest");
    const raw = try pack.readManifest(a, io, opts.archive_path, "manifest.json", error.InvalidCurseForgeManifest);
    const manifest = try parseJson(Manifest, a, raw, error.InvalidCurseForgeManifest);
    if (!std.mem.eql(u8, manifest.manifestType, "minecraftModpack") or manifest.manifestVersion != 1)
        return error.UnsupportedCurseForgeManifest;
    if (manifest.name.len == 0 or !mojang.isSafeVersionId(manifest.minecraft.version)) return error.InvalidCurseForgeManifest;
    if (!mojang.isSafeVersionId(manifest.overrides) or std.ascii.eqlIgnoreCase(manifest.overrides, "manifest.json"))
        return error.UnsafePath;
    if (opts.account_name) |account| {
        if (!mojang.isSafeVersionId(account)) return error.UnsafePath;
    }
    if (opts.ram_mb == 0) return error.InvalidInstance;
    const loader = try loaderSpec(manifest);
    const name = if (opts.instance_name) |explicit| try a.dupe(u8, explicit) else try pack.sanitizeInstanceName(a, manifest.name);
    const directory = try instances.directory(a, eng.root_dir, name);

    var project_ids: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
    var file_ids: std.AutoArrayHashMapUnmanaged(u32, u32) = .empty;
    for (manifest.files) |ref| {
        if (!ref.required and !opts.include_optional) continue;
        if (ref.projectID == 0 or ref.fileID == 0) return error.InvalidCurseForgeManifest;
        try project_ids.put(a, ref.projectID, {});
        const entry = try file_ids.getOrPut(a, ref.fileID);
        if (entry.found_existing and entry.value_ptr.* != ref.projectID) return error.InvalidCurseForgeManifest;
        entry.value_ptr.* = ref.projectID;
    }
    var projects: std.AutoHashMapUnmanaged(u32, Project) = .empty;
    var metadata: std.AutoHashMapUnmanaged(u32, File) = .empty;
    if (file_ids.count() > 0) {
        const key = try apiKey(eng, opts.api_key);
        eng.emitStage("Resolving CurseForge files");
        projects = try fetchBatch(Project, eng, a, transport, key, project_ids.keys());
        metadata = try fetchBatch(File, eng, a, transport, key, file_ids.keys());
    }

    const lock = try eng.acquireRootLock();
    defer lock.close(io);
    try pack.checkInstanceDirectory(io, eng.root_dir, name);
    try pack.checkInstance(a, io, directory, opts.overwrite);

    var tasks: std.ArrayList(downloader.Task) = .empty;
    var manual: std.ArrayList(ManualFile) = .empty;
    var files: pack.Files = .{};
    var manual_supplied: usize = 0;
    var copies: std.ArrayList(ManualCopy) = .empty;
    for (file_ids.keys(), file_ids.values()) |file_id, project_id| {
        if (eng.isCancelled()) return error.Canceled;
        const project_info = projects.get(project_id);
        const file_info = metadata.get(file_id);
        if (file_info) |file| {
            if (file.modId != project_id) return error.InvalidCurseForgeResponse;
        }
        if (project_info == null or file_info == null) {
            const staging = try std.fmt.allocPrint(a, "{s}/manual-downloads/{s}/{d}-{d}", .{ eng.root_dir, name, project_id, file_id });
            if (try findManualCopy(a, io, staging, file_info)) |copy| {
                const key = try pack.pathKey(a, copy.relative);
                if (files.contains(key)) return error.CurseForgeFilenameConflict;
                try pack.checkInstanceFile(io, directory, copy.relative);
                try files.put(a, key, .{ .path = copy.relative, .origin = .manual, .project_id = project_id, .file_id = file_id });
                try copies.append(a, copy);
                manual_supplied += 1;
            } else {
                try manual.append(a, .{
                    .project_id = project_id,
                    .file_id = file_id,
                    .filename = if (file_info) |file| file.fileName else null,
                    .destination = staging,
                    .destination_kind = .folder,
                    .website_url = try websiteFileUrl(a, project_info, project_id, file_id),
                    .sha1 = if (file_info) |file| try fileSha1(file) else null,
                    .size = if (file_info) |file| file.fileLength else null,
                });
            }
            continue;
        }
        const project = project_info.?;
        const file = file_info.?;
        const kind = std.enums.fromInt(ProjectType, project.classId orelse return error.UnsupportedCurseForgeProjectType) orelse
            return error.UnsupportedCurseForgeProjectType;
        const folder = kind.folder() orelse return error.UnsupportedCurseForgeProjectType;
        if (!mojang.isSafeVersionId(file.fileName)) return error.UnsafePath;
        const relative = try std.fmt.allocPrint(a, "{s}/{s}", .{ folder, file.fileName });
        const key = try pack.pathKey(a, relative);
        if (files.contains(key)) return error.CurseForgeFilenameConflict;
        try pack.checkInstanceFile(io, directory, relative);
        const dest = try std.fmt.allocPrint(a, "{s}/{s}", .{ directory, relative });
        const sha1 = try fileSha1(file);
        const url = if (project.allowModDistribution != false and file.isAvailable) file.downloadUrl else null;
        const automatic = if (url) |link| link.len > 0 else false;
        try files.put(a, key, .{
            .path = relative,
            .origin = if (automatic) .download else .manual,
            .project_id = project_id,
            .file_id = file_id,
        });
        if (automatic) {
            if (!std.ascii.startsWithIgnoreCase(url.?, "https://")) return error.InvalidCurseForgeResponse;
            try tasks.append(a, .{ .url = url.?, .dest_path = dest, .sha1 = sha1, .size = file.fileLength });
        } else if (downloader.verifyFileHashes(io, dest, sha1, null, file.fileLength)) {
            manual_supplied += 1;
        } else {
            try manual.append(a, .{
                .project_id = project_id,
                .file_id = file_id,
                .filename = file.fileName,
                .destination = dest,
                .destination_kind = .file,
                .website_url = try websiteFileUrl(a, project, project_id, file_id),
                .sha1 = sha1,
                .size = file.fileLength,
            });
        }
    }

    var response: ImportResponse = .{
        .status = .manual_download_required,
        .instance_name = name,
        .minecraft_version = manifest.minecraft.version,
        .manual_files = manual.items,
    };
    if (manual.items.len > 0) {
        for (manual.items) |item| {
            const cwd = std.Io.Dir.cwd();
            switch (item.destination_kind) {
                .file => try cwd.createDirPath(io, std.Io.Dir.path.dirname(item.destination).?),
                .folder => for (content_folders) |folder| {
                    const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ item.destination, folder });
                    try cwd.createDirPath(io, dir);
                },
            }
        }
        return .{ .arena = arena, .response = response };
    }

    const profile = try pack.prepare(a, eng, manifest.minecraft.version, loader);
    const stats = try pack.download(eng, tasks.items);
    for (copies.items) |copy| {
        if (eng.isCancelled()) return error.Canceled;
        const destination = try std.fmt.allocPrint(a, "{s}/{s}", .{ directory, copy.relative });
        const cwd = std.Io.Dir.cwd();
        try cwd.copyFile(copy.source, cwd, destination, io, .{ .make_path = true, .replace = true });
    }
    response.overrides_copied = try pack.finalize(a, eng, opts.archive_path, directory, &.{manifest.overrides}, &files, .{
        .name = name,
        .version_id = profile.version_id,
        .modloader = profile.loader,
        .ram_mb = opts.ram_mb,
        .account_name = opts.account_name,
        .pack = .{
            .provider = .curseforge,
            .name = manifest.name,
            .version = manifest.version,
            .minecraft_version = manifest.minecraft.version,
            .project_id = if (manifest.projectID == 0) null else manifest.projectID,
            .files = &.{},
        },
    });
    response.status = .imported;
    response.version_id = profile.version_id;
    response.loader = profile.loader;
    response.files_downloaded = stats.downloaded;
    response.files_skipped = stats.skipped + manual_supplied;
    return .{ .arena = arena, .response = response };
}

test "CurseForge search encodes filters and validates API pagination" {
    const a = std.testing.allocator;
    const path = try searchPath(a, .{
        .query = "A+B & C",
        .project_type = .modpack,
        .game_version = "1.21.1",
        .loader = .neoforge,
        .limit = 50,
        .offset = 100,
    });
    defer a.free(path);
    try std.testing.expectEqualStrings("/mods/search?gameId=432&pageSize=50&index=100&classId=4471&searchFilter=A%2BB%20%26%20C&gameVersion=1.21.1&modLoaderType=6", path);
    try std.testing.expectError(error.InvalidCurseForgeSearch, searchPath(a, .{ .limit = 51 }));
    try std.testing.expectError(error.InvalidCurseForgeSearch, searchPath(a, .{ .loader = .fabric }));
    try std.testing.expectError(error.InvalidCurseForgeSearch, searchPath(a, .{ .offset = 9990 }));
}

fn fixtureTransport(_: *engine.Engine, a: std.mem.Allocator, key: []const u8, path: []const u8, body: ?[]const u8) !http.HttpResponse {
    try std.testing.expectEqualStrings("fixture-key", key);
    if (std.mem.eql(u8, path, "/mods")) {
        try std.testing.expectEqualStrings("{\"modIds\":[10,20,30]}", body.?);
        return .{ .status = .ok, .body = try a.dupe(u8,
            \\{"data":[
            \\ {"id":10,"gameId":432,"name":"Restricted","slug":"restricted","classId":6,"allowModDistribution":false,
            \\  "links":{"websiteUrl":"https://www.curseforge.com/minecraft/mc-mods/restricted"}},
            \\ {"id":20,"gameId":432,"name":"Resource pack","slug":"resource","classId":12}
            \\]}
        ) };
    }
    try std.testing.expectEqualStrings("/mods/files", path);
    try std.testing.expectEqualStrings("{\"fileIds\":[100,200,300]}", body.?);
    return .{ .status = .ok, .body = try a.dupe(u8,
        \\{"data":[
        \\ {"id":100,"modId":10,"gameId":432,"fileName":"blocked.jar","isAvailable":true,"fileLength":3,
        \\  "downloadUrl":"https://invalid.example/should-never-be-used.jar",
        \\  "hashes":[{"algo":1,"value":"a9993e364706816aba3e25717850c26c9cd0d89d"}]},
        \\ {"id":200,"modId":20,"gameId":432,"fileName":"resource.zip","isAvailable":true,"fileLength":3,
        \\  "downloadUrl":"https://invalid.example/resource.zip",
        \\  "hashes":[{"algo":1,"value":"a9993e364706816aba3e25717850c26c9cd0d89d"}]}
        \\]}
    ) };
}

test "CurseForge ZIP resumes only with a verified manual file and records its baseline" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const pack_test = @import("pack_test.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const archive = try std.fmt.allocPrint(a, "{s}/pack.zip", .{root});
    defer a.free(archive);
    const zip = try pack_test.buildStoreZip(a, &.{
        .{ .name = "manifest.json", .data =
        \\{"manifestType":"minecraftModpack","manifestVersion":1,"name":"Pack Test","version":"1.2.3","projectID":42,
        \\ "minecraft":{"version":"test-game","modLoaders":[]},"overrides":"custom",
        \\ "files":[{"projectID":10,"fileID":100,"required":true},{"projectID":20,"fileID":200,"required":true},
        \\          {"projectID":30,"fileID":300,"required":true},{"projectID":40,"fileID":400,"required":false}]}
        },
        .{ .name = "custom/config/example.txt", .data = "override" },
    });
    defer a.free(zip);
    try tmp.dir.writeFile(io, .{ .sub_path = "pack.zip", .data = zip });
    const eng = try engine.Engine.init(a, .{ .root_dir = root });
    defer eng.deinit();
    var opts: ImportOptions = .{ .archive_path = archive, .api_key = "", .include_optional = false };
    try std.testing.expectError(error.CurseForgeApiKeyRequired, importWithTransport(eng, opts, fixtureTransport));
    opts.api_key = "fixture-key";

    const first = try importWithTransport(eng, opts, fixtureTransport);
    defer first.deinit();
    try std.testing.expectEqual(.manual_download_required, first.response.status);
    try std.testing.expectEqual(@as(usize, 2), first.response.manual_files.len);
    const manual = first.response.manual_files[0];
    try std.testing.expectEqualStrings("blocked.jar", manual.filename.?);
    try std.testing.expect(std.mem.endsWith(u8, manual.destination, "instances/Pack Test/mods/blocked.jar"));
    try std.testing.expectEqualStrings("https://www.curseforge.com/minecraft/mc-mods/restricted/files/100", manual.website_url);
    const missing_metadata = first.response.manual_files[1];
    try std.testing.expectEqual(.folder, missing_metadata.destination_kind);
    try std.testing.expectEqual(@as(?[]const u8, null), missing_metadata.filename);
    try std.testing.expectEqualStrings("https://www.curseforge.com/projects/30", missing_metadata.website_url);
    try std.testing.expect(std.mem.endsWith(u8, missing_metadata.destination, "manual-downloads/Pack Test/30-300"));
    try std.testing.expectError(error.FileNotFound, eng.loadInstance("Pack Test"));

    try tmp.dir.writeFile(io, .{ .sub_path = "instances/Pack Test/mods/blocked.jar", .data = "xyz" });
    const wrong_hash = try importWithTransport(eng, opts, fixtureTransport);
    defer wrong_hash.deinit();
    try std.testing.expectEqual(.manual_download_required, wrong_hash.response.status);

    try tmp.dir.writeFile(io, .{ .sub_path = "instances/Pack Test/mods/blocked.jar", .data = "abc" });
    try tmp.dir.createDirPath(io, "instances/Pack Test/resourcepacks");
    try tmp.dir.writeFile(io, .{ .sub_path = "instances/Pack Test/resourcepacks/resource.zip", .data = "abc" });
    try tmp.dir.writeFile(io, .{ .sub_path = "manual-downloads/Pack Test/30-300/shaderpacks/manual.zip", .data = "manual-shader" });
    try pack_test.cacheVanilla(a, io, tmp.dir);
    const imported = try importWithTransport(eng, opts, fixtureTransport);
    defer imported.deinit();
    try std.testing.expectEqual(.imported, imported.response.status);
    try std.testing.expectEqualStrings("test-game", imported.response.version_id.?);
    try std.testing.expectEqual(@as(usize, 3), imported.response.files_skipped);
    try std.testing.expectEqual(@as(usize, 1), imported.response.overrides_copied);
    try std.testing.expectEqual(@as(usize, 0), imported.response.manual_files.len);

    const config = try eng.loadInstance("Pack Test");
    defer config.deinit();
    const baseline = config.value.pack.?;
    try std.testing.expectEqual(.curseforge, baseline.provider);
    try std.testing.expectEqualStrings("1.2.3", baseline.version);
    try std.testing.expectEqual(@as(?u32, 42), baseline.project_id);
    try std.testing.expectEqual(@as(usize, 4), baseline.files.len);
    try std.testing.expectEqual(.manual, baseline.files[0].origin);
    try std.testing.expectEqual(@as(?u32, 100), baseline.files[0].file_id);
    try std.testing.expectEqualStrings("resourcepacks/resource.zip", baseline.files[1].path);
    try std.testing.expectEqual(.manual, baseline.files[2].origin);
    try std.testing.expectEqualStrings("shaderpacks/manual.zip", baseline.files[2].path);
    try std.testing.expectEqual(.override, baseline.files[3].origin);
    try std.testing.expectEqualStrings("config/example.txt", baseline.files[3].path);
    var digest: [64]u8 = undefined;
    std.crypto.hash.sha2.Sha512.hash("override", &digest, .{});
    const expected = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(&expected, baseline.files[3].sha512.?);
    try std.testing.expectError(error.InstanceAlreadyExists, importWithTransport(eng, opts, fixtureTransport));
}
