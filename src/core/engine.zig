const std = @import("std");
const builtin = @import("builtin");
const events = @import("events.zig");
const http = @import("http.zig");
const mojang = @import("mojang.zig");
const downloader = @import("downloader.zig");
const runner = @import("runner.zig");
const java = @import("java.zig");
const auth = @import("auth.zig");
const instances = @import("instance.zig");
const modloaders = @import("modloaders.zig");
const curseforge = @import("curseforge.zig");
const mrpack = @import("mrpack.zig");
const modrinth = @import("modrinth.zig");
const fabric = @import("modloaders/fabric.zig");
const forge = @import("modloaders/forge.zig");

pub const Config = struct {
    root_dir: []const u8,
    max_concurrent_downloads: u32 = 16,
    on_event: ?events.Callback = null,
    userdata: ?*anyopaque = null,
    environ_map: ?*const std.process.Environ.Map = null,
};

pub const LaunchOptions = struct {
    instance_dir: []const u8,
    version_id: []const u8,
    username: []const u8,
    uuid: []const u8,
    access_token: ?[]const u8 = null,
    custom_auth_url: ?[]const u8 = null,
    ram_mb: u32 = 4096,
    jvm_args: ?[]const []const u8 = null,
    game_args: ?[]const []const u8 = null,
    window_width: ?u32 = null,
    window_height: ?u32 = null,
    java_path: ?[]const u8 = null,
    offline: bool = false,
    environ_map: ?*const std.process.Environ.Map = null,
};

pub const Engine = struct {
    allocator: std.mem.Allocator,
    threaded: std.Io.Threaded,
    root_dir: []u8,
    max_concurrent_downloads: u32,
    on_event: ?events.Callback,
    userdata: ?*anyopaque,
    environ_map: ?*const std.process.Environ.Map,
    cancelled: std.atomic.Value(bool),
    child_mutex: std.Io.Mutex,
    active_child: ?*std.process.Child,

    const NativeJar = struct {
        path: []const u8,
        sha1: ?[]const u8,
    };

    /// The allocator must be thread-safe for download workers and process output readers.
    pub fn init(allocator: std.mem.Allocator, config: Config) !*Engine {
        const self = try allocator.create(Engine);
        errdefer allocator.destroy(self);

        const root_copy = try allocator.dupe(u8, config.root_dir);
        errdefer allocator.free(root_copy);

        self.* = .{
            .allocator = allocator,
            .threaded = .init(allocator, .{
                .async_limit = .unlimited,
            }),
            .root_dir = root_copy,
            .max_concurrent_downloads = if (config.max_concurrent_downloads == 0)
                16
            else
                config.max_concurrent_downloads,
            .on_event = config.on_event,
            .userdata = config.userdata,
            .environ_map = config.environ_map,
            .cancelled = .init(false),
            .child_mutex = .init,
            .active_child = null,
        };
        return self;
    }

    pub fn deinit(self: *Engine) void {
        const alloc = self.allocator;
        self.threaded.deinit();
        alloc.free(self.root_dir);
        alloc.destroy(self);
    }

    pub fn io(self: *Engine) std.Io {
        return self.threaded.io();
    }

    pub fn isCancelled(self: *const Engine) bool {
        return self.cancelled.load(.acquire);
    }

    pub fn resetCancel(self: *Engine) void {
        self.cancelled.store(false, .release);
    }

    /// Safe to call from another thread to cancel downloads or terminate the active process.
    pub fn cancel(self: *Engine) void {
        self.cancelled.store(true, .release);
        const io_handle = self.io();
        self.child_mutex.lockUncancelable(io_handle);
        defer self.child_mutex.unlock(io_handle);
        if (self.active_child) |child| {
            if (child.id != null) child.kill(io_handle);
            self.active_child = null;
        }
    }

    pub fn setActiveChild(self: *Engine, child_opt: ?*std.process.Child) void {
        const io_handle = self.io();
        self.child_mutex.lockUncancelable(io_handle);
        defer self.child_mutex.unlock(io_handle);
        if (child_opt) |child| {
            if (self.cancelled.load(.acquire)) {
                if (child.id != null) child.kill(io_handle);
                self.active_child = null;
                return;
            }
        }
        self.active_child = child_opt;
    }

    pub fn emit(self: *const Engine, event: events.Event) void {
        if (self.on_event) |cb| {
            cb(event, self.userdata);
        }
    }

    pub fn emitStage(self: *const Engine, stage_name: []const u8) void {
        self.emit(.{ .type = .stage, .text = stage_name });
    }

    pub fn onDownloadProgress(completed: usize, total: usize, label: []const u8, userdata: ?*anyopaque) void {
        const self: *const Engine = @ptrCast(@alignCast(userdata orelse return));
        self.emit(.{
            .type = .progress,
            .current = completed,
            .total = total,
            .text = label,
        });
    }

    pub fn onDownloadFailure(task: downloader.Task, err: anyerror, userdata: ?*anyopaque) void {
        const self: *const Engine = @ptrCast(@alignCast(userdata orelse return));
        if (err == error.Canceled) return;
        var buffer: [384]u8 = undefined;
        const name = std.Io.Dir.path.basename(task.dest_path);
        const message = std.fmt.bufPrint(&buffer, "{s}: {s}", .{ name, @errorName(err) }) catch name;
        self.emit(.{ .type = .err, .text = message });
    }

    pub fn fetchManifestJson(self: *Engine) ![]u8 {
        self.resetCancel();
        return try mojang.ensureManifestRawWithCancel(self.allocator, self.io(), self.root_dir, &self.cancelled);
    }

    fn appendUniqueTask(
        a: std.mem.Allocator,
        tasks: *std.ArrayList(downloader.Task),
        seen_paths: *std.StringHashMapUnmanaged(void),
        task: downloader.Task,
    ) !void {
        const gop = try seen_paths.getOrPut(a, task.dest_path);
        if (gop.found_existing) return;
        try tasks.append(a, task);
    }

    pub fn acquireRootLock(self: *Engine) !std.Io.File {
        const io_handle = self.io();
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io_handle, self.root_dir);
        const lock_path = try std.fmt.allocPrint(self.allocator, "{s}/.zigniter-install.lock", .{self.root_dir});
        defer self.allocator.free(lock_path);
        return while (true) {
            if (self.isCancelled()) return error.Canceled;
            break cwd.createFile(io_handle, lock_path, .{
                .truncate = false,
                .lock = .exclusive,
                .lock_nonblocking = true,
            }) catch |err| switch (err) {
                error.WouldBlock => {
                    try std.Io.sleep(io_handle, .fromMilliseconds(200), .awake);
                    continue;
                },
                else => return err,
            };
        };
    }

    pub fn prepareVersion(self: *Engine, version_query: []const u8) !void {
        self.resetCancel();
        try self.prepareVersionLocked(version_query);
    }

    pub fn prepareVersionLocked(self: *Engine, version_query: []const u8) !void {
        if (!mojang.isSafeVersionId(version_query)) return mojang.Error.UnsafePath;
        const lock = try self.acquireRootLock();
        defer lock.close(self.io());
        try self.prepareVersionInternal(version_query);
    }

    pub fn prepareVersionInternal(self: *Engine, version_query: []const u8) !void {
        if (!mojang.isSafeVersionId(version_query)) return mojang.Error.UnsafePath;
        if (self.isCancelled()) return error.Canceled;
        try std.Io.Dir.cwd().createDirPath(self.io(), self.root_dir);

        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        self.emitStage("Resolving version metadata");
        const resolved = try mojang.resolveVersionChainWithCancel(a, self.io(), self.root_dir, version_query, true, &self.cancelled);
        const meta = resolved.meta;
        if (self.isCancelled()) return error.Canceled;

        // Offline launches resolve latest and snapshot through the cached alias.
        if (!std.mem.eql(u8, version_query, meta.id)) {
            const alias_path = try std.fmt.allocPrint(a, "{s}/versions/.alias_{s}", .{ self.root_dir, version_query });
            http.writeFileAtomic(a, self.io(), alias_path, meta.id) catch {};
        }

        self.emitStage("Fetching asset index");
        const assets = try mojang.ensureAssetIndexWithCancel(self.allocator, self.io(), self.root_dir, meta.assetIndex.?, &self.cancelled);
        defer assets.deinit(self.allocator);

        if (self.isCancelled()) return error.Canceled;

        var tasks: std.ArrayList(downloader.Task) = .empty;
        var seen_paths: std.StringHashMapUnmanaged(void) = .empty;

        const client_path = try std.fmt.allocPrint(a, "{s}/versions/{s}/{s}.jar", .{ self.root_dir, resolved.jar_id, resolved.jar_id });
        const client = resolved.client;
        try appendUniqueTask(a, &tasks, &seen_paths, .{
            .url = if (client) |artifact| artifact.url else "",
            .dest_path = client_path,
            .sha1 = if (client) |artifact| artifact.sha1 else null,
            .size = if (client) |artifact| artifact.size else null,
        });

        if (meta.logging) |log_cfg| {
            if (log_cfg.client) |cl| {
                if (!mojang.isSafeVersionId(cl.file.id)) return mojang.Error.UnsafePath;
                const log_path = try std.fmt.allocPrint(a, "{s}/assets/log_configs/{s}", .{ self.root_dir, cl.file.id });
                try appendUniqueTask(a, &tasks, &seen_paths, .{
                    .url = cl.file.url,
                    .dest_path = log_path,
                    .sha1 = cl.file.sha1,
                    .size = cl.file.size,
                });
            }
        }

        var allowed_libs: usize = 0;
        var native_jars: std.ArrayList(NativeJar) = .empty;

        for (meta.libraries) |lib| {
            if (!mojang.isLibraryAllowed(lib)) continue;

            if (try mojang.libraryArtifact(a, lib)) |art| {
                allowed_libs += 1;
                const dest = try std.fmt.allocPrint(a, "{s}/libraries/{s}", .{ self.root_dir, art.path.? });
                try appendUniqueTask(a, &tasks, &seen_paths, .{
                    .url = art.url,
                    .dest_path = dest,
                    .sha1 = art.sha1,
                    .size = art.size,
                });
                if (mojang.isNativeLibraryName(lib.name)) {
                    try native_jars.append(a, .{ .path = dest, .sha1 = art.sha1 });
                }
            }

            if (mojang.extractNativeArtifact(lib)) |nat_art| {
                if (nat_art.path) |rel_path| {
                    if (!mojang.isSafeRelativePath(rel_path)) return mojang.Error.UnsafePath;
                    const dest = try std.fmt.allocPrint(a, "{s}/libraries/{s}", .{ self.root_dir, rel_path });
                    try appendUniqueTask(a, &tasks, &seen_paths, .{
                        .url = nat_art.url,
                        .dest_path = dest,
                        .sha1 = nat_art.sha1,
                        .size = nat_art.size,
                    });
                    try native_jars.append(a, .{ .path = dest, .sha1 = nat_art.sha1 });
                }
            }
        }

        for (assets.items) |item| {
            const prefix = item.hash[0..2];
            const url = try std.fmt.allocPrint(
                a,
                "https://resources.download.minecraft.net/{s}/{s}",
                .{ prefix, item.hash },
            );
            const dest = try std.fmt.allocPrint(a, "{s}/assets/objects/{s}/{s}", .{ self.root_dir, prefix, item.hash });
            try appendUniqueTask(a, &tasks, &seen_paths, .{
                .url = url,
                .dest_path = dest,
                .sha1 = item.hash,
                .size = item.size,
            });
        }

        var info_buf: [256]u8 = undefined;
        const prep_msg = try std.fmt.bufPrint(
            &info_buf,
            "Prepared {s} (Java {d}): {d} libs + {d} assets = {d} files",
            .{ meta.id, meta.requiredJavaMajor(), allowed_libs, assets.items.len, tasks.items.len },
        );
        self.emitStage(prep_msg);

        const stats = try downloader.downloadAll(self.allocator, self.io(), tasks.items, .{
            .concurrency = self.max_concurrent_downloads,
            .on_progress = onDownloadProgress,
            .on_failure = onDownloadFailure,
            .userdata = self,
            .cancel_flag = &self.cancelled,
        });

        var done_buf: [192]u8 = undefined;
        const mb = @as(f64, @floatFromInt(stats.bytes_downloaded)) / (1024.0 * 1024.0);
        const done_msg = try std.fmt.bufPrint(
            &done_buf,
            "Download complete: {d} downloaded ({d:.1} MB), {d} verified in cache",
            .{ stats.downloaded, mb, stats.skipped },
        );
        self.emitStage(done_msg);

        // Virtual indexes require assets at their logical paths under assets/virtual/legacy.
        if (assets.is_virtual) {
            self.emitStage("Materializing legacy virtual assets");
            const virtual_dir = try std.fmt.allocPrint(a, "{s}/assets/virtual/legacy", .{self.root_dir});
            try mojang.materializeAssets(a, self.io(), self.root_dir, assets, virtual_dir);
        }

        if (native_jars.items.len > 0) {
            const natives_path = try std.fmt.allocPrint(a, "{s}/versions/{s}/natives", .{ self.root_dir, meta.id });
            const stamp_path = try std.fmt.allocPrint(a, "{s}/.zigniter-stamp", .{natives_path});

            var stamp_hasher = std.crypto.hash.Sha1.init(.{});
            for (native_jars.items) |nat| {
                stamp_hasher.update(nat.sha1 orelse nat.path);
                stamp_hasher.update("\n");
            }
            var stamp_digest: [20]u8 = undefined;
            stamp_hasher.final(&stamp_digest);
            const expected_stamp = std.fmt.bytesToHex(stamp_digest, .lower);

            const already_extracted = blk: {
                const cached_stamp = std.Io.Dir.cwd().readFileAlloc(
                    self.io(),
                    stamp_path,
                    a,
                    .limited(256),
                ) catch break :blk false;
                break :blk std.mem.eql(u8, std.mem.trimEnd(u8, cached_stamp, "\r\n "), &expected_stamp);
            };

            if (!already_extracted) {
                self.emitStage("Extracting natives");
                try std.Io.Dir.cwd().deleteTree(self.io(), natives_path);
                var natives_dir = try std.Io.Dir.cwd().createDirPathOpen(self.io(), natives_path, .{});
                defer natives_dir.close(self.io());

                var rand_bytes: [4]u8 = undefined;
                self.io().random(&rand_bytes);
                const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
                const tmp_root = try std.fmt.allocPrint(a, "{s}/versions/{s}/_natives_tmp_{s}", .{
                    self.root_dir,
                    meta.id,
                    &rand_hex,
                });
                defer std.Io.Dir.cwd().deleteTree(self.io(), tmp_root) catch {};

                for (native_jars.items, 0..) |nat, idx| {
                    if (self.isCancelled()) return error.Canceled;

                    const tmp_path = try std.fmt.allocPrint(a, "{s}/{d}", .{ tmp_root, idx });
                    try std.Io.Dir.cwd().createDirPath(self.io(), tmp_path);

                    var tmp_dir = try std.Io.Dir.cwd().openDir(self.io(), tmp_path, .{ .iterate = true });
                    defer tmp_dir.close(self.io());

                    var jar_file = try std.Io.Dir.cwd().openFile(self.io(), nat.path, .{ .mode = .read_only });
                    defer jar_file.close(self.io());

                    var read_buf: [4096]u8 = undefined;
                    var file_reader = jar_file.reader(self.io(), &read_buf);
                    var iter = try std.zip.Iterator.init(&file_reader);
                    var filename_buf: [4096]u8 = undefined;
                    while (try iter.next()) |entry| {
                        if (self.isCancelled()) return error.Canceled;
                        const entry_name = try entry.getFilename(&file_reader, &filename_buf, .{ .allow_backslashes = true });
                        if (!mojang.isSafeRelativePath(entry_name)) return mojang.Error.UnsafePath;
                        const base = std.Io.Dir.path.basename(entry_name);
                        if (!isNativePathForHost(entry_name) or !isNativeBinary(base)) continue;
                        try entry.extract(&file_reader, .{ .allow_backslashes = true }, &filename_buf, tmp_dir);
                    }

                    var walker = try tmp_dir.walk(a);
                    defer walker.deinit();

                    while (try walker.next(self.io())) |ent| {
                        if (ent.kind != .file) continue;
                        if (!isNativePathForHost(ent.path) or !isNativeBinary(ent.basename)) continue;

                        try tmp_dir.copyFile(ent.path, natives_dir, ent.basename, self.io(), .{ .replace = true });
                        if (builtin.os.tag != .windows) {
                            if (natives_dir.openFile(self.io(), ent.basename, .{ .mode = .read_only })) |nf_val| {
                                var nf = nf_val;
                                defer nf.close(self.io());
                                nf.setPermissions(self.io(), .fromMode(0o755)) catch {};
                            } else |_| {}
                        }
                    }
                }

                try natives_dir.writeFile(self.io(), .{
                    .sub_path = ".zigniter-stamp",
                    .data = &expected_stamp,
                });
            }
        }

        if (try java.ensureRuntime(self, meta.javaVersion orelse .{})) |java_exe| {
            self.allocator.free(java_exe);
        } else {
            return runner.RunnerError.JavaNotFound;
        }
    }

    fn isNativeTokenForHost(tok: []const u8) bool {
        if (std.ascii.eqlIgnoreCase(tok, "windows") or
            std.ascii.eqlIgnoreCase(tok, "win") or
            std.ascii.eqlIgnoreCase(tok, "win32"))
        {
            return builtin.os.tag == .windows;
        } else if (std.ascii.eqlIgnoreCase(tok, "win64")) {
            return builtin.os.tag == .windows and builtin.cpu.arch == .x86_64;
        } else if (std.ascii.eqlIgnoreCase(tok, "linux")) {
            return builtin.os.tag == .linux;
        } else if (std.ascii.eqlIgnoreCase(tok, "macos") or
            std.ascii.eqlIgnoreCase(tok, "macosx") or
            std.ascii.eqlIgnoreCase(tok, "osx") or
            std.ascii.eqlIgnoreCase(tok, "darwin"))
        {
            return builtin.os.tag == .macos;
        } else if (std.ascii.eqlIgnoreCase(tok, "x64") or
            std.ascii.eqlIgnoreCase(tok, "x86_64") or
            std.ascii.eqlIgnoreCase(tok, "amd64"))
        {
            return builtin.cpu.arch == .x86_64;
        } else if (std.ascii.eqlIgnoreCase(tok, "x86") or
            std.ascii.eqlIgnoreCase(tok, "i386") or
            std.ascii.eqlIgnoreCase(tok, "i686"))
        {
            return builtin.cpu.arch == .x86;
        } else if (std.ascii.eqlIgnoreCase(tok, "arm64") or
            std.ascii.eqlIgnoreCase(tok, "aarch64"))
        {
            return builtin.cpu.arch == .aarch64;
        } else if (std.ascii.eqlIgnoreCase(tok, "arm32") or
            std.ascii.eqlIgnoreCase(tok, "armhf") or
            std.ascii.eqlIgnoreCase(tok, "armel") or
            std.ascii.eqlIgnoreCase(tok, "arm") or
            std.ascii.eqlIgnoreCase(tok, "ppc64le") or
            std.ascii.eqlIgnoreCase(tok, "riscv64") or
            std.ascii.eqlIgnoreCase(tok, "loongarch64"))
        {
            return false;
        }
        return true;
    }

    fn isNativePathForHost(rel_path: []const u8) bool {
        var it = std.mem.tokenizeAny(u8, rel_path, "/\\");
        while (it.next()) |seg| {
            // Do not split leaf filenames (e.g. libopenal.so or libusb-1.0.so) on hyphens.
            if (isNativeBinary(seg)) continue;
            if (!isNativeTokenForHost(seg)) return false;
            if (std.mem.indexOfAny(u8, seg, "-_") != null) {
                var prev_tok: ?[]const u8 = null;
                var sub = std.mem.tokenizeAny(u8, seg, "-_");
                while (sub.next()) |tok| {
                    if (prev_tok) |pt| {
                        // JNA / OSHI style "...-x86-64" means x86_64, not 32-bit x86.
                        if (std.ascii.eqlIgnoreCase(pt, "x86") and std.mem.eql(u8, tok, "64")) {
                            if (builtin.cpu.arch != .x86_64) return false;
                            prev_tok = null;
                            continue;
                        }
                        if (!isNativeTokenForHost(pt)) return false;
                    }
                    prev_tok = tok;
                }
                if (prev_tok) |pt| {
                    if (!isNativeTokenForHost(pt)) return false;
                }
            }
        }
        return true;
    }

    fn isNativeBinary(filename: []const u8) bool {
        if (std.mem.endsWith(u8, filename, ".dll") or
            std.mem.endsWith(u8, filename, ".so") or
            std.mem.endsWith(u8, filename, ".dylib") or
            std.mem.endsWith(u8, filename, ".jnilib"))
        {
            return true;
        }
        if (std.mem.indexOf(u8, filename, ".so.")) |idx| {
            const suffix = filename[idx + 4 ..];
            if (suffix.len == 0) return false;
            var has_digit = false;
            for (suffix) |c| {
                if (std.ascii.isDigit(c)) {
                    has_digit = true;
                } else if (c != '.') {
                    return false;
                }
            }
            return has_digit;
        }
        return false;
    }

    test "native library names accept versioned ELF suffixes only" {
        try std.testing.expect(isNativeBinary("libx.so.6"));
        try std.testing.expect(isNativeBinary("libx.so.1.2"));
        try std.testing.expect(!isNativeBinary("libx.so.txt"));
        try std.testing.expect(!isNativeBinary("libx.so.sha1"));
    }

    test "native paths reject foreign OS and architecture segments" {
        try std.testing.expect(isNativePathForHost("natives/" ++ @tagName(builtin.os.tag) ++ "/lib.so"));
        if (builtin.os.tag != .windows) try std.testing.expect(!isNativePathForHost("natives/windows/lib.dll"));
        if (builtin.cpu.arch != .x86_64) try std.testing.expect(!isNativePathForHost("natives/x64/lib.so"));
        if (builtin.cpu.arch == .x86_64) try std.testing.expect(!isNativePathForHost("natives/aarch64/lib.so"));
        if (builtin.os.tag == .linux and builtin.cpu.arch == .x86_64) {
            try std.testing.expect(isNativePathForHost("com/sun/jna/linux-x86-64/libjnidispatch.so"));
            try std.testing.expect(!isNativePathForHost("com/sun/jna/linux-aarch64/libjnidispatch.so"));
            try std.testing.expect(!isNativePathForHost("com/sun/jna/linux-x86/libjnidispatch.so"));
        }
        if (builtin.os.tag == .windows and builtin.cpu.arch == .x86_64) {
            try std.testing.expect(isNativePathForHost("com/sun/jna/win32-x86-64/jnidispatch.dll"));
            try std.testing.expect(!isNativePathForHost("com/sun/jna/win32-x86/jnidispatch.dll"));
        }
    }

    pub fn listModloaderVersions(self: *Engine, kind: modloaders.Kind, game_version: []const u8) !std.json.Parsed([]const modloaders.Version) {
        if (!mojang.isSafeVersionId(game_version)) return error.UnsafePath;
        self.resetCancel();
        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        errdefer self.allocator.destroy(arena);
        arena.* = .init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const versions = switch (kind) {
            .fabric, .quilt => try fabric.listWithCancel(a, self.io(), kind, game_version, &self.cancelled),
            .forge, .neoforge => try forge.listWithCancel(a, self.io(), kind, game_version, &self.cancelled),
        };
        return .{ .arena = arena, .value = versions };
    }

    pub fn installModloader(self: *Engine, kind: modloaders.Kind, game_version: []const u8, version: ?[]const u8) !modloaders.Installed {
        self.resetCancel();
        return try self.installModloaderLocked(kind, game_version, version);
    }

    pub fn installModloaderLocked(self: *Engine, kind: modloaders.Kind, game_version: []const u8, version: ?[]const u8) !modloaders.Installed {
        const lock = try self.acquireRootLock();
        defer lock.close(self.io());
        return self.installModloaderInternal(kind, game_version, version);
    }

    pub fn installModloaderInternal(self: *Engine, kind: modloaders.Kind, game_version: []const u8, version: ?[]const u8) !modloaders.Installed {
        if (!mojang.isSafeVersionId(game_version)) return error.UnsafePath;
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        self.emitStage("Installing modloader");
        const profile = switch (kind) {
            .fabric, .quilt => try fabric.writeProfileWithCancel(a, self.io(), self.root_dir, kind, game_version, version, &self.cancelled),
            .forge, .neoforge => try forge.writeProfile(self, a, kind, game_version, version),
        };
        try self.prepareVersionInternal(profile.id);
        const id = try self.allocator.dupe(u8, profile.id);
        errdefer self.allocator.free(id);
        return .{ .id = id, .loader_version = try self.allocator.dupe(u8, profile.loader_version) };
    }

    pub fn saveInstance(self: *Engine, config: instances.Config) !void {
        const dir = try instances.directory(self.allocator, self.root_dir, config.name);
        defer self.allocator.free(dir);
        try instances.save(self.allocator, self.io(), dir, config);
    }

    pub fn loadInstance(self: *Engine, name: []const u8) !std.json.Parsed(instances.Config) {
        const dir = try instances.directory(self.allocator, self.root_dir, name);
        defer self.allocator.free(dir);
        const config = try instances.load(self.allocator, self.io(), dir);
        errdefer config.deinit();
        if (!std.mem.eql(u8, config.value.name, name)) return error.InvalidInstance;
        return config;
    }

    pub fn listInstances(self: *Engine) !instances.List {
        return instances.listInstances(self.allocator, self.io(), self.root_dir);
    }

    pub fn launchInstance(self: *Engine, name: []const u8, overrides: instances.LaunchOverrides) !void {
        self.resetCancel();
        const dir = try instances.directory(self.allocator, self.root_dir, name);
        defer self.allocator.free(dir);
        const config = try self.loadInstance(name);
        defer config.deinit();

        const account_name = resolveInstanceAccountName(config.value, overrides);
        var account = if (account_name.len == 0) null else try self.loadAccount(account_name);
        defer if (account) |*acc| acc.deinit(self.allocator);
        if (account) |*acc| {
            if (!overrides.offline and overrides.access_token == null) {
                if (auth.ensureFreshAccount(self, acc)) |updated| {
                    if (updated) self.saveAccount(account_name, acc.*) catch {};
                } else |err| {
                    if (err == error.Canceled) return error.Canceled;
                    self.emit(.{ .type = .stage, .text = "Account refresh failed; using cached credentials" });
                }
            }
        }
        if (self.isCancelled()) return error.Canceled;

        const username_overridden = overrides.username != null and
            (account == null or !std.mem.eql(u8, overrides.username.?, account.?.username));
        const use_account_auth = account != null and
            (!username_overridden or overrides.access_token != null or overrides.uuid != null);

        const username = overrides.username orelse if (account) |acc| acc.username else "Player";
        const generated_uuid = if (overrides.uuid == null and !use_account_auth)
            try mojang.offlineUuid(self.allocator, username)
        else
            null;
        defer if (generated_uuid) |uuid| self.allocator.free(uuid);
        const uuid = overrides.uuid orelse generated_uuid orelse account.?.uuid;
        var opts = instances.merge(dir, config.value, overrides, username, uuid);
        if ((opts.window_width == null) != (opts.window_height == null) or
            opts.window_width == 0 or opts.window_height == 0)
        {
            return error.InvalidInstance;
        }
        if (account) |acc| {
            if (use_account_auth) {
                opts.access_token = overrides.access_token orelse acc.access_token;
                opts.custom_auth_url = overrides.custom_auth_url orelse acc.custom_auth_url;
            }
        }
        if (!opts.offline) try self.prepareVersionLocked(opts.version_id);
        try self.launchPrepared(opts);
    }

    pub fn launch(self: *Engine, opts: LaunchOptions) !void {
        try runner.launch(self, opts);
    }

    pub fn launchPrepared(self: *Engine, opts: LaunchOptions) !void {
        try runner.launchInternal(self, opts, false);
    }

    pub fn loginMicrosoft(self: *Engine, opts: auth.MicrosoftAuthOptions) !auth.Account {
        return try auth.loginMicrosoft(self, opts);
    }

    pub fn refreshMicrosoft(
        self: *Engine,
        refresh_token: []const u8,
        client_id: ?[]const u8,
    ) !auth.Account {
        return try auth.refreshMicrosoft(self, refresh_token, client_id, true);
    }

    pub fn authenticateYggdrasil(
        self: *Engine,
        server_url: []const u8,
        username: []const u8,
        password: []const u8,
    ) !auth.Account {
        return try auth.authenticateYggdrasil(self, server_url, username, password);
    }

    pub fn refreshYggdrasil(
        self: *Engine,
        server_url: []const u8,
        access_token: []const u8,
        client_token: ?[]const u8,
    ) !auth.Account {
        return try auth.refreshYggdrasil(self, server_url, access_token, client_token);
    }

    pub fn saveAccount(self: *Engine, account_name: []const u8, account: auth.Account) !void {
        try auth.saveAccount(self.allocator, self.io(), self.root_dir, account_name, account);
    }

    pub fn loadAccount(self: *Engine, account_name: []const u8) !auth.Account {
        return try auth.loadAccount(self.allocator, self.io(), self.root_dir, account_name);
    }

    pub fn refreshAccount(self: *Engine, account: *auth.Account) !bool {
        self.resetCancel();
        return try auth.ensureFreshAccount(self, account);
    }

    pub fn listAccounts(self: *Engine) ![][]u8 {
        return try auth.listAccounts(self.allocator, self.io(), self.root_dir);
    }

    pub fn deleteAccount(self: *Engine, account_name: []const u8) !void {
        try auth.deleteAccount(self.allocator, self.io(), self.root_dir, account_name);
    }

    pub fn deleteInstance(self: *Engine, name: []const u8) !void {
        try instances.delete(self.allocator, self.io(), self.root_dir, name);
    }

    pub fn searchCurseForge(self: *Engine, opts: curseforge.SearchOptions) !curseforge.SearchResult {
        return curseforge.search(self, opts);
    }

    pub fn importCurseForge(self: *Engine, opts: curseforge.ImportOptions) !curseforge.ImportResult {
        return curseforge.importModpack(self, opts);
    }

    pub fn importMrpack(self: *Engine, opts: mrpack.ImportOptions) !mrpack.ImportResult {
        return try mrpack.importModpack(self, opts);
    }

    pub fn searchModrinth(self: *Engine, opts: modrinth.SearchOptions) !modrinth.SearchResult {
        return try modrinth.search(self, opts);
    }

    pub fn listModrinthVersions(
        self: *Engine,
        project: []const u8,
        game_version: ?[]const u8,
        loader: ?modloaders.Kind,
    ) !modrinth.VersionList {
        return try modrinth.listVersions(self, project, game_version, loader);
    }

    pub fn installModrinthProject(self: *Engine, opts: modrinth.InstallOptions) !modrinth.InstallResult {
        return try modrinth.installProject(self, opts);
    }

    pub fn listInstanceMods(self: *Engine, instance_name: []const u8) !modrinth.InstalledModList {
        return try modrinth.loadInstalledMods(self.allocator, self.io(), self.root_dir, instance_name);
    }

    pub fn removeInstanceMod(self: *Engine, instance_name: []const u8, target: []const u8) !void {
        try modrinth.removeInstalledMod(self.allocator, self.io(), self.root_dir, instance_name, target);
    }

    pub fn findSystemJava(self: *Engine, major_version: u32) ?[]u8 {
        return java.findSystemJava(self.allocator, self.io(), self.environ_map, major_version);
    }
};

fn resolveInstanceAccountName(config: instances.Config, overrides: instances.LaunchOverrides) []const u8 {
    if (overrides.account_name) |name| return name;
    if (overrides.username != null or overrides.access_token != null) return "";
    return config.account_name orelse "";
}

test "resolveInstanceAccountName skips saved account when username or token is overridden" {
    const cfg: instances.Config = .{
        .name = "Example",
        .version_id = "1.21.11",
        .account_name = "main",
    };
    try std.testing.expectEqualStrings("main", resolveInstanceAccountName(cfg, .{}));
    try std.testing.expectEqualStrings("alt", resolveInstanceAccountName(cfg, .{ .account_name = "alt" }));
    try std.testing.expectEqualStrings("", resolveInstanceAccountName(cfg, .{ .username = "Steve" }));
    try std.testing.expectEqualStrings("", resolveInstanceAccountName(cfg, .{ .access_token = "tok" }));
    try std.testing.expectEqualStrings("main", resolveInstanceAccountName(cfg, .{
        .account_name = "main",
        .username = "Steve",
    }));
}
