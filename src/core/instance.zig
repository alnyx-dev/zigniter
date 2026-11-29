const std = @import("std");
const engine = @import("engine.zig");
const http = @import("http.zig");
const mojang = @import("mojang.zig");
const modloaders = @import("modloaders.zig");

pub const config_file = "zigniter.instance.json";
const config_limit = 32 * 1024 * 1024;

pub const PackFile = struct {
    path: []const u8,
    origin: enum { download, manual, override },
    sha512: ?[]const u8 = null,
    size: u64 = 0,
    url: ?[]const u8 = null,
    project_id: ?u32 = null,
    file_id: ?u32 = null,
};

pub const Pack = struct {
    provider: enum { modrinth, curseforge },
    name: []const u8,
    version: []const u8,
    minecraft_version: []const u8,
    project_id: ?u32 = null,
    files: []const PackFile,
};

pub const Modloader = struct {
    type: modloaders.Kind,
    version: []const u8,
};

pub const Config = struct {
    name: []const u8,
    version_id: []const u8,
    modloader: ?Modloader = null,
    ram_mb: ?u32 = null,
    java_path: ?[]const u8 = null,
    jvm_args: []const []const u8 = &.{},
    game_args: []const []const u8 = &.{},
    window_width: ?u32 = null,
    window_height: ?u32 = null,
    account_name: ?[]const u8 = null,
    pack: ?Pack = null,
};

pub const LaunchOverrides = struct {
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

pub fn merge(dir: []const u8, config: Config, overrides: LaunchOverrides, username: []const u8, uuid: []const u8) engine.LaunchOptions {
    const effective_ram: u32 = if (overrides.ram_mb) |r|
        (if (r > 0) r else config.ram_mb orelse 4096)
    else
        (config.ram_mb orelse 4096);
    return .{
        .instance_dir = dir,
        .version_id = overrides.version_id orelse config.version_id,
        .username = username,
        .uuid = uuid,
        .access_token = overrides.access_token,
        .custom_auth_url = overrides.custom_auth_url,
        .ram_mb = effective_ram,
        .java_path = overrides.java_path orelse config.java_path,
        .jvm_args = overrides.jvm_args orelse config.jvm_args,
        .game_args = overrides.game_args orelse config.game_args,
        .window_width = overrides.window_width orelse config.window_width,
        .window_height = overrides.window_height orelse config.window_height,
        .offline = overrides.offline,
    };
}

fn validate(config: Config) !void {
    if (!mojang.isSafeVersionId(config.name) or !mojang.isSafeVersionId(config.version_id)) return error.UnsafePath;
    if (config.account_name) |name| if (!mojang.isSafeVersionId(name)) return error.UnsafePath;
    if (config.ram_mb == 0) return error.InvalidInstance;
    if (config.modloader) |loader| if (loader.version.len == 0) return error.InvalidInstance;
    if ((config.window_width == null) != (config.window_height == null) or
        config.window_width == 0 or config.window_height == 0) return error.InvalidInstance;
}

pub fn directory(a: std.mem.Allocator, root: []const u8, name: []const u8) ![]const u8 {
    if (!mojang.isSafeVersionId(name)) return error.UnsafePath;
    return std.fmt.allocPrint(a, "{s}/instances/{s}", .{ root, name });
}

pub fn save(a: std.mem.Allocator, io: std.Io, dir: []const u8, config: Config) !void {
    try validate(config);
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, config_file });
    defer a.free(path);
    const raw = try std.json.Stringify.valueAlloc(a, config, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    defer a.free(raw);
    if (raw.len > config_limit) return error.InvalidInstance;
    try http.writeFileAtomic(a, io, path, raw);
}

pub fn load(a: std.mem.Allocator, io: std.Io, dir: []const u8) !std.json.Parsed(Config) {
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, config_file });
    defer a.free(path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(config_limit));
    defer a.free(raw);
    const config = try std.json.parseFromSlice(Config, a, raw, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
    errdefer config.deinit();
    try validate(config.value);
    return config;
}

pub fn delete(a: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8) !void {
    const dir = try directory(a, root, name);
    defer a.free(dir);
    var check = try std.Io.Dir.cwd().openDir(io, dir, .{});
    check.close(io);
    try std.Io.Dir.cwd().deleteTree(io, dir);
}

pub const List = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Config,

    pub fn deinit(self: List) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub fn listInstances(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !List {
    var result: List = .{ .arena = .init(allocator), .items = &.{} };
    errdefer result.deinit();
    const a = result.arena.allocator();
    const instances = try std.fmt.allocPrint(a, "{s}/instances", .{root});
    var dir = std.Io.Dir.cwd().openDir(io, instances, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return result,
        else => return err,
    };
    defer dir.close(io);
    var iter = dir.iterate();
    var configs: std.ArrayList(Config) = .empty;
    while (try iter.next(io)) |entry| {
        if ((entry.kind != .directory and entry.kind != .sym_link) or !mojang.isSafeVersionId(entry.name)) continue;
        const path = try directory(a, root, entry.name);
        const cfg_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ path, config_file });
        const raw = std.Io.Dir.cwd().readFileAlloc(io, cfg_path, a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        const cfg = std.json.parseFromSliceLeaky(Config, a, raw, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        validate(cfg) catch continue;
        if (!std.mem.eql(u8, cfg.name, entry.name)) continue;
        try configs.append(a, cfg);
    }
    std.mem.sort(Config, configs.items, {}, struct {
        fn less(_: void, lhs: Config, rhs: Config) bool {
            return std.mem.order(u8, lhs.name, rhs.name) == .lt;
        }
    }.less);
    result.items = configs.items;
    return result;
}

test "instance profile round trip and explicit overrides" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const dir = try directory(a, root, "Example");
    defer a.free(dir);
    try save(a, io, dir, .{
        .name = "Example",
        .version_id = "fabric-loader-0.20.1-26.3",
        .modloader = .{ .type = .fabric, .version = "0.20.1" },
        .ram_mb = 8192,
        .jvm_args = &.{"-Dtest=instance"},
        .game_args = &.{ "--sample", "value with spaces" },
        .window_width = 1280,
        .window_height = 720,
        .account_name = "saved",
    });
    const profiles = try listInstances(a, io, root);
    defer profiles.deinit();
    try std.testing.expectEqual(@as(usize, 1), profiles.items.len);
    const config = profiles.items[0];
    try std.testing.expectEqualStrings("0.20.1", config.modloader.?.version);
    try std.testing.expectEqualStrings("saved", config.account_name.?);
    const opts = merge(dir, config, .{ .ram_mb = 2048, .jvm_args = &.{} }, "Player", "0123456789abcdef0123456789abcdef");
    try std.testing.expectEqual(@as(u32, 2048), opts.ram_mb);
    try std.testing.expectEqual(@as(usize, 0), opts.jvm_args.?.len);
    try std.testing.expectEqualStrings("value with spaces", opts.game_args.?[1]);
    try std.testing.expectEqual(@as(?u32, 1280), opts.window_width);

    try temp.dir.createDirPath(io, "instances/Broken");
    try temp.dir.writeFile(io, .{ .sub_path = "instances/Broken/zigniter.instance.json", .data = "{corrupted" });
    const with_broken = try listInstances(a, io, root);
    defer with_broken.deinit();
    try std.testing.expectEqual(@as(usize, 1), with_broken.items.len);

    try delete(a, io, root, "Example");
    const after_delete = try listInstances(a, io, root);
    defer after_delete.deinit();
    try std.testing.expectEqual(@as(usize, 0), after_delete.items.len);
    try std.testing.expectError(error.FileNotFound, delete(a, io, root, "Example"));
}
