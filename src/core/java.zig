const std = @import("std");
const builtin = @import("builtin");
const http = @import("http.zig");
const mojang = @import("mojang.zig");
const downloader = @import("downloader.zig");
const engine_mod = @import("engine.zig");

pub const ALL_RUNTIMES_URL =
    "https://launchermeta.mojang.com/v1/products/java-runtime/2ec0cc96c44e5a76b9c8b7c39df7210883d12871/all.json";

const path_sep = if (builtin.os.tag == .windows) "\\" else "/";

pub const Error = error{
    InvalidRuntimeManifest,
    Sha256Mismatch,
    ArchiveExtractFailed,
};

const RuntimeManifestInfo = struct {
    platform_key: []const u8,
    url: []const u8,
    sha1: []const u8,
    version_name: []const u8,
};

const SymlinkTask = struct {
    path: []const u8,
    target: []const u8,
};

fn platformCandidates() []const []const u8 {
    return switch (builtin.os.tag) {
        .windows => switch (builtin.cpu.arch) {
            .x86_64 => &.{"windows-x64"},
            .x86 => &.{"windows-x86"},
            .aarch64 => &.{ "windows-arm64", "windows-x64" },
            else => &.{},
        },
        .linux => switch (builtin.cpu.arch) {
            .x86_64 => &.{"linux"},
            .x86 => &.{"linux-i386"},
            else => &.{},
        },
        .macos => switch (builtin.cpu.arch) {
            .aarch64 => &.{ "mac-os-arm64", "mac-os" },
            .x86_64 => &.{"mac-os"},
            else => &.{},
        },
        else => &.{},
    };
}

fn findRuntimeInAllJson(root_val: std.json.Value, component: []const u8) ?RuntimeManifestInfo {
    if (root_val != .object) return null;

    for (platformCandidates()) |plat_key| {
        const plat_val = root_val.object.get(plat_key) orelse continue;
        if (plat_val != .object) continue;

        const comp_val = plat_val.object.get(component) orelse continue;
        if (comp_val != .array or comp_val.array.items.len == 0) continue;

        const first = comp_val.array.items[0];
        if (first != .object) continue;

        const man_val = first.object.get("manifest") orelse continue;
        if (man_val != .object) continue;

        const url_v = man_val.object.get("url") orelse continue;
        const sha1_v = man_val.object.get("sha1") orelse continue;
        if (url_v != .string or sha1_v != .string) continue;

        var ver_name: []const u8 = component;
        if (first.object.get("version")) |ver_obj| {
            if (ver_obj == .object) {
                if (ver_obj.object.get("name")) |name_v| {
                    if (name_v == .string) ver_name = name_v.string;
                }
            }
        }

        return .{
            .platform_key = plat_key,
            .url = url_v.string,
            .sha1 = sha1_v.string,
            .version_name = ver_name,
        };
    }
    return null;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    const f = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch return false;
    f.close(io);
    return true;
}

pub fn verifySha256(data: []const u8, expected_hex: []const u8) bool {
    if (expected_hex.len != 64) return false;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    return std.ascii.eqlIgnoreCase(&actual, expected_hex);
}

pub fn resolveComponent(buf: []u8, info: mojang.JavaVersionInfo) []const u8 {
    if (info.component) |comp| {
        if (comp.len > 0) return comp;
    }
    return switch (info.majorVersion) {
        8 => "jre-legacy",
        16 => "java-runtime-alpha",
        17 => "java-runtime-gamma",
        21 => "java-runtime-delta",
        25 => "java-runtime-epsilon",
        else => std.fmt.bufPrint(buf, "temurin-{d}", .{info.majorVersion}) catch "temurin",
    };
}

pub fn findInstalledExecutable(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    java_info: mojang.JavaVersionInfo,
) ?[]u8 {
    var comp_buf: [64]u8 = undefined;
    const component = resolveComponent(&comp_buf, java_info);
    if (!mojang.isSafeVersionId(component)) return null;

    const trimmed_root = std.mem.trimEnd(u8, root_dir, "/\\");
    const stamp_path = std.fmt.allocPrint(allocator, "{s}{s}runtimes{s}{s}{s}.zigniter-stamp", .{
        trimmed_root,
        path_sep,
        path_sep,
        component,
        path_sep,
    }) catch return null;
    defer allocator.free(stamp_path);

    const stamp = std.Io.Dir.cwd().readFileAlloc(io, stamp_path, allocator, .limited(4096)) catch return null;
    defer allocator.free(stamp);
    const trimmed_stamp = std.mem.trim(u8, stamp, "\r\n \t");
    if (std.mem.startsWith(u8, trimmed_stamp, "major=")) {
        const eol = std.mem.indexOfScalar(u8, trimmed_stamp, '\n') orelse return null;
        const major = std.fmt.parseInt(u32, std.mem.trim(u8, trimmed_stamp[6..eol], "\r"), 10) catch return null;
        if (major != java_info.majorVersion) return null;
    }

    const candidates: []const []const u8 = switch (builtin.os.tag) {
        .windows => &.{"bin\\java.exe"},
        .macos => &.{ "jre.bundle/Contents/Home/bin/java", "Contents/Home/bin/java", "bin/java" },
        else => &.{"bin/java"},
    };

    for (candidates) |rel| {
        const path = std.fmt.allocPrint(allocator, "{s}{s}runtimes{s}{s}{s}{s}", .{
            trimmed_root,
            path_sep,
            path_sep,
            component,
            path_sep,
            rel,
        }) catch return null;

        if (fileExists(io, path)) {
            return path;
        }
        allocator.free(path);
    }
    return null;
}

pub fn parseJavaVersionOutput(text: []const u8) ?u32 {
    // Parse line-by-line looking for `version "` so noise like
    // `Picked up JAVA_TOOL_OPTIONS: "-Dfile.encoding=UTF-8"` is ignored.
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const marker = "version \"";
        const pos = std.mem.indexOf(u8, line, marker) orelse continue;
        const start = pos + marker.len;
        const end_q = std.mem.indexOfScalarPos(u8, line, start, '"') orelse continue;
        const ver_str = line[start..end_q];
        if (ver_str.len == 0) continue;

        const slice = if (std.mem.startsWith(u8, ver_str, "1.")) ver_str[2..] else ver_str;
        var end: usize = 0;
        while (end < slice.len and std.ascii.isDigit(slice[end])) : (end += 1) {}
        if (end == 0) continue;

        if (std.fmt.parseInt(u32, slice[0..end], 10)) |major| {
            return major;
        } else |_| {}
    }
    return null;
}

fn probeJavaMajor(
    io: std.Io,
    exe_path: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) ?u32 {
    if (!fileExists(io, exe_path)) return null;

    var child = std.process.spawn(io, .{
        .argv = &.{ exe_path, "-version" },
        .environ_map = environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch return null;

    var waited = false;
    errdefer if (!waited) {
        if (child.id != null) child.kill(io);
        if (child.id != null) _ = child.wait(io) catch {};
    };

    const PipeDrain = struct {
        file: ?std.Io.File,
        io: std.Io,
        buf: []u8,
        len: usize = 0,

        fn run(self: *@This()) void {
            const file = self.file orelse return;
            var read_buf: [1024]u8 = undefined;
            var fr = file.reader(self.io, &read_buf);
            // Keep draining once the capture buffer fills so the JVM can exit.
            while (true) {
                const n = fr.interface.readSliceShort(&read_buf) catch break;
                if (n == 0) break;

                const space = self.buf.len - self.len;
                const copy = @min(space, n);
                if (copy > 0) {
                    @memcpy(self.buf[self.len..][0..copy], read_buf[0..copy]);
                    self.len += copy;
                }
            }
        }
    };

    var stderr_buf: [4096]u8 = undefined;
    var stdout_buf: [4096]u8 = undefined;

    var stderr_ctx: PipeDrain = .{ .file = child.stderr, .io = io, .buf = &stderr_buf };
    var stdout_ctx: PipeDrain = .{ .file = child.stdout, .io = io, .buf = &stdout_buf };

    // Drain both pipes concurrently so neither can fill up and block the JVM.
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    if (stderr_ctx.file != null) group.async(io, PipeDrain.run, .{&stderr_ctx});
    if (stdout_ctx.file != null) group.async(io, PipeDrain.run, .{&stdout_ctx});
    group.await(io) catch {};

    waited = true;
    const term = child.wait(io) catch return null;
    switch (term) {
        .exited => |c| if (c != 0) return null,
        else => return null,
    }

    if (parseJavaVersionOutput(stderr_buf[0..stderr_ctx.len])) |major| return major;
    return parseJavaVersionOutput(stdout_buf[0..stdout_ctx.len]);
}

fn tryCandidate(
    a: std.mem.Allocator,
    io: std.Io,
    seen: *std.StringHashMapUnmanaged(?u32),
    environ_map: ?*const std.process.Environ.Map,
    candidate_path: []const u8,
    required_major: u32,
    allow_newer: bool,
) bool {
    const gop = seen.getOrPut(a, candidate_path) catch return false;
    if (!gop.found_existing) {
        gop.value_ptr.* = probeJavaMajor(io, candidate_path, environ_map);
    }
    const major = gop.value_ptr.* orelse return false;
    return if (allow_newer)
        (major >= required_major and major <= required_major + 4)
    else
        (major == required_major);
}

fn scanJvmVendorDir(
    a: std.mem.Allocator,
    io: std.Io,
    seen: *std.StringHashMapUnmanaged(?u32),
    environ_map: ?*const std.process.Environ.Map,
    base_dir: []const u8,
    required_major: u32,
    allow_newer: bool,
) ?[]const u8 {
    const trimmed_base = std.mem.trimEnd(u8, base_dir, "/\\");
    var dir = std.Io.Dir.cwd().openDir(io, trimmed_base, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    const rel_bins: []const []const u8 = if (builtin.os.tag == .windows)
        &.{"bin\\java.exe"}
    else if (builtin.os.tag == .macos)
        &.{ "Contents/Home/bin/java", "libexec/openjdk.jdk/Contents/Home/bin/java", "bin/java" }
    else
        &.{"bin/java"};

    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .directory and ent.kind != .sym_link) continue;

        for (rel_bins) |rb| {
            const full = std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}", .{
                trimmed_base,
                path_sep,
                ent.name,
                path_sep,
                rb,
            }) catch continue;
            if (tryCandidate(a, io, seen, environ_map, full, required_major, allow_newer)) {
                return full;
            }
        }
    }
    return null;
}

fn envGetIgnoreCase(env: *const std.process.Environ.Map, target_key: []const u8) ?[]const u8 {
    if (env.get(target_key)) |v| return v;
    if (builtin.os.tag != .windows) return null;
    var it = env.iterator();
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, target_key)) return entry.value_ptr.*;
    }
    return null;
}

fn findSystemJavaPass(
    allocator: std.mem.Allocator,
    a: std.mem.Allocator,
    io: std.Io,
    seen: *std.StringHashMapUnmanaged(?u32),
    environ_map: ?*const std.process.Environ.Map,
    required_major: u32,
    allow_newer: bool,
) ?[]u8 {
    const exe_name = if (builtin.os.tag == .windows) "java.exe" else "java";

    if (environ_map) |env| {
        if (envGetIgnoreCase(env, "JAVA_HOME")) |jh| {
            const trimmed_jh = std.mem.trimEnd(u8, jh, "/\\");
            if (trimmed_jh.len > 0) {
                const cand = std.fmt.allocPrint(a, "{s}{s}bin{s}{s}", .{
                    trimmed_jh,
                    path_sep,
                    path_sep,
                    exe_name,
                }) catch null;
                if (cand) |c| {
                    if (tryCandidate(a, io, seen, environ_map, c, required_major, allow_newer)) {
                        return allocator.dupe(u8, c) catch null;
                    }
                }
            }
        }

        if (envGetIgnoreCase(env, "PATH")) |path_env| {
            const sep: u8 = if (builtin.os.tag == .windows) ';' else ':';
            var pit = std.mem.tokenizeScalar(u8, path_env, sep);
            while (pit.next()) |dir_entry| {
                const unquoted = std.mem.trim(u8, dir_entry, " \t\"");
                const trimmed = std.mem.trimEnd(u8, unquoted, "/\\");
                if (trimmed.len == 0) continue;
                const cand = std.fmt.allocPrint(a, "{s}{s}{s}", .{ trimmed, path_sep, exe_name }) catch continue;
                if (tryCandidate(a, io, seen, environ_map, cand, required_major, allow_newer)) {
                    return allocator.dupe(u8, cand) catch null;
                }
            }
        }
    }

    if (builtin.os.tag == .windows) {
        const vendors = [_][]const u8{
            "Java",
            "Eclipse Adoptium",
            "Microsoft",
            "Zulu",
            "BellSoft",
            "Amazon Corretto",
            "Semeru",
        };
        const pf_raw = if (environ_map) |m|
            (m.get("ProgramFiles") orelse m.get("PROGRAMFILES") orelse m.get("ProgramW6432") orelse "C:\\Program Files")
        else
            "C:\\Program Files";
        const pf = std.mem.trimEnd(u8, pf_raw, "/\\");
        for (vendors) |v| {
            const base = std.fmt.allocPrint(a, "{s}\\{s}", .{ pf, v }) catch continue;
            if (scanJvmVendorDir(a, io, seen, environ_map, base, required_major, allow_newer)) |found| {
                return allocator.dupe(u8, found) catch null;
            }
        }
        if (environ_map) |m| {
            if (m.get("ProgramFiles(x86)") orelse m.get("PROGRAMFILES(X86)")) |pf86_raw| {
                const pf86 = std.mem.trimEnd(u8, pf86_raw, "/\\");
                for (vendors) |v| {
                    const base = std.fmt.allocPrint(a, "{s}\\{s}", .{ pf86, v }) catch continue;
                    if (scanJvmVendorDir(a, io, seen, environ_map, base, required_major, allow_newer)) |found| {
                        return allocator.dupe(u8, found) catch null;
                    }
                }
            }
            if (m.get("LOCALAPPDATA") orelse m.get("LocalAppData")) |local_raw| {
                const local_app = std.mem.trimEnd(u8, local_raw, "/\\");
                for (vendors) |v| {
                    const base = std.fmt.allocPrint(a, "{s}\\Programs\\{s}", .{ local_app, v }) catch continue;
                    if (scanJvmVendorDir(a, io, seen, environ_map, base, required_major, allow_newer)) |found| {
                        return allocator.dupe(u8, found) catch null;
                    }
                }
            }
        }
    } else if (builtin.os.tag == .macos) {
        const bases = [_][]const u8{
            "/Library/Java/JavaVirtualMachines",
            "/opt/homebrew/opt",
            "/usr/local/opt",
        };
        for (bases) |base| {
            if (scanJvmVendorDir(a, io, seen, environ_map, base, required_major, allow_newer)) |found| {
                return allocator.dupe(u8, found) catch null;
            }
        }
    } else {
        const bases = [_][]const u8{
            "/usr/lib/jvm",
            "/usr/lib64/jvm",
            "/usr/java",
            "/opt/java",
        };
        for (bases) |base| {
            if (scanJvmVendorDir(a, io, seen, environ_map, base, required_major, allow_newer)) |found| {
                return allocator.dupe(u8, found) catch null;
            }
        }
    }

    return null;
}

/// Finds an already installed system Java matching the required major version (JAVA_HOME, PATH, standard locations).
/// Prefers an exact major-version match, and for Java 17+ falls back to newer installed JVMs.
pub fn findSystemJava(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: ?*const std.process.Environ.Map,
    required_major: u32,
) ?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var seen: std.StringHashMapUnmanaged(?u32) = .empty;
    if (findSystemJavaPass(allocator, a, io, &seen, environ_map, required_major, false)) |exact| {
        return exact;
    }
    if (required_major >= 17) {
        return findSystemJavaPass(allocator, a, io, &seen, environ_map, required_major, true);
    }
    return null;
}

fn adoptiumOs() ?[]const u8 {
    return switch (builtin.os.tag) {
        .windows => "windows",
        .linux => "linux",
        .macos => "mac",
        else => null,
    };
}

fn adoptiumArch() ?[]const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "x64",
        .x86 => "x86",
        .aarch64 => "aarch64",
        else => null,
    };
}

const AdoptiumProgressCtx = struct {
    eng: *const engine_mod.Engine,
    total_bytes: u64,
    label: []const u8,
    last_pct: u64 = 999,
};

fn onAdoptiumBytes(bytes_written: u64, userdata: ?*anyopaque) void {
    const ctx: *AdoptiumProgressCtx = @ptrCast(@alignCast(userdata orelse return));
    if (ctx.total_bytes > 0) {
        const pct = @min((bytes_written * 100) / ctx.total_bytes, 100);
        if (pct == ctx.last_pct) return;
        ctx.last_pct = pct;
        ctx.eng.emit(.{
            .type = .progress,
            .current = pct,
            .total = 100,
            .text = ctx.label,
        });
    } else {
        ctx.eng.emit(.{
            .type = .progress,
            .current = bytes_written / 1024,
            .total = 0,
            .text = ctx.label,
        });
    }
}

fn installFromAdoptium(
    eng: *engine_mod.Engine,
    a: std.mem.Allocator,
    java_info: mojang.JavaVersionInfo,
    component: []const u8,
    runtime_dir: []const u8,
    stamp_path: []const u8,
) !?[]u8 {
    if (eng.isCancelled()) return error.Canceled;

    const io = eng.io();
    const os_name = adoptiumOs() orelse return null;
    const arch_name = adoptiumArch() orelse return null;

    var link_url: ?[]const u8 = null;
    var sha256_hex: ?[]const u8 = null;
    var pkg_name: ?[]const u8 = null;
    var pkg_size: u64 = 0;
    var ver_label: []const u8 = "temurin";

    const image_types = [_][]const u8{ "jre", "jdk" };
    for (image_types) |img| {
        if (eng.isCancelled()) return error.Canceled;

        const api_url = try std.fmt.allocPrint(
            a,
            "https://api.adoptium.net/v3/assets/latest/{d}/hotspot" ++
                "?architecture={s}&image_type={s}&os={s}&vendor=eclipse",
            .{ java_info.majorVersion, arch_name, img, os_name },
        );

        const json_raw = http.fetchBytesWithCancel(a, io, api_url, &eng.cancelled) catch |err| {
            if (err == error.Canceled or eng.isCancelled()) return error.Canceled;
            continue;
        };
        const parsed = std.json.parseFromSlice(std.json.Value, a, json_raw, .{}) catch continue;
        if (parsed.value != .array or parsed.value.array.items.len == 0) continue;

        const first = parsed.value.array.items[0];
        if (first != .object) continue;

        const bin_v = first.object.get("binary") orelse continue;
        if (bin_v != .object) continue;
        const pkg_v = bin_v.object.get("package") orelse continue;
        if (pkg_v != .object) continue;

        const l_v = pkg_v.object.get("link") orelse continue;
        const c_v = pkg_v.object.get("checksum") orelse continue;
        const n_v = pkg_v.object.get("name") orelse continue;
        if (l_v != .string or c_v != .string or n_v != .string) continue;

        if (pkg_v.object.get("size")) |sz_v| {
            if (sz_v == .integer and sz_v.integer > 0) {
                pkg_size = @intCast(sz_v.integer);
            }
        }

        if (first.object.get("version")) |ver_obj| {
            if (ver_obj == .object) {
                if (ver_obj.object.get("semver")) |sv| {
                    if (sv == .string) ver_label = sv.string;
                }
            }
        }

        link_url = l_v.string;
        sha256_hex = c_v.string;
        pkg_name = n_v.string;
        break;
    }

    const dl_url = link_url orelse return null;
    const expected_sha256 = sha256_hex orelse return null;
    const filename = pkg_name orelse return null;

    var msg_buf: [192]u8 = undefined;
    const dl_msg = try std.fmt.bufPrint(
        &msg_buf,
        "Downloading Temurin Java {s} ({s}-{s}) via Adoptium",
        .{ ver_label, os_name, arch_name },
    );
    eng.emitStage(dl_msg);

    const cwd = std.Io.Dir.cwd();
    const runtimes_root = try std.fmt.allocPrint(a, "{s}/runtimes", .{eng.root_dir});
    try cwd.createDirPath(io, runtimes_root);

    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);

    const is_zip = std.mem.endsWith(u8, filename, ".zip");
    const archive_path = if (is_zip)
        try std.fmt.allocPrint(a, "{s}/_{s}_tmp_{s}.zip", .{ runtimes_root, component, &rand_hex })
    else
        try std.fmt.allocPrint(a, "{s}/_{s}_{s}.tar.gz", .{ runtimes_root, component, &rand_hex });
    defer cwd.deleteFile(io, archive_path) catch {};

    var prog_ctx: AdoptiumProgressCtx = .{
        .eng = eng,
        .total_bytes = pkg_size,
        .label = filename,
    };

    const archive = try http.downloadToFileWithOptions(a, io, dl_url, archive_path, .{
        .cancel_flag = &eng.cancelled,
        .on_bytes = onAdoptiumBytes,
        .userdata = &prog_ctx,
    });
    const actual_sha256 = std.fmt.bytesToHex(archive.sha256, .lower);
    if (!std.ascii.eqlIgnoreCase(&actual_sha256, expected_sha256)) {
        return Error.Sha256Mismatch;
    }

    if (eng.isCancelled()) return error.Canceled;

    const tmp_root = try std.fmt.allocPrint(a, "{s}/_{s}_tmp_{s}", .{
        runtimes_root,
        component,
        &rand_hex,
    });
    defer cwd.deleteTree(io, tmp_root) catch {};
    try cwd.createDirPath(io, tmp_root);

    if (is_zip) {
        {
            var tmp_dir = try cwd.openDir(io, tmp_root, .{ .iterate = true });
            defer tmp_dir.close(io);

            var zip_file = try cwd.openFile(io, archive_path, .{ .mode = .read_only });
            defer zip_file.close(io);

            var read_buf: [4096]u8 = undefined;
            var file_reader = zip_file.reader(io, &read_buf);
            var iter = try std.zip.Iterator.init(&file_reader);
            var filename_buf: [4096]u8 = undefined;
            while (try iter.next()) |entry| {
                if (eng.isCancelled()) return error.Canceled;
                const entry_name = try entry.getFilename(&file_reader, &filename_buf, .{ .allow_backslashes = true });
                if (!mojang.isSafeRelativePath(entry_name)) return mojang.Error.UnsafePath;
                try entry.extract(&file_reader, .{ .allow_backslashes = true }, &filename_buf, tmp_dir);
            }
        }

        if (eng.isCancelled()) return error.Canceled;

        // Copy the path before the walker releases it and close directories before renaming on Windows.
        var home_rel: ?[]const u8 = null;
        {
            var walker_dir = try cwd.openDir(io, tmp_root, .{ .iterate = true });
            defer walker_dir.close(io);
            var walker = try walker_dir.walk(a);
            defer walker.deinit();

            while (try walker.next(io)) |ent| {
                if (ent.kind != .file) continue;
                if (std.mem.endsWith(u8, ent.path, "bin/java.exe") or
                    std.mem.endsWith(u8, ent.path, "bin\\java.exe") or
                    std.mem.endsWith(u8, ent.path, "bin/java"))
                {
                    if (std.Io.Dir.path.dirname(ent.path)) |bin_dir| {
                        if (std.Io.Dir.path.dirname(bin_dir)) |hr| {
                            home_rel = try a.dupe(u8, hr);
                        }
                    }
                    break;
                }
            }
        }

        cwd.deleteTree(io, runtime_dir) catch {};
        if (home_rel) |hr| {
            const src_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ tmp_root, hr });
            try cwd.rename(src_dir, cwd, runtime_dir, io);
        } else {
            try cwd.rename(tmp_root, cwd, runtime_dir, io);
        }
    } else {
        {
            var tar_file = try cwd.openFile(io, archive_path, .{ .mode = .read_only });
            defer tar_file.close(io);
            var input_buf: [32 * 1024]u8 = undefined;
            var file_reader = tar_file.reader(io, &input_buf);
            var inflate_window: [std.compress.flate.max_window_len]u8 = undefined;
            var decompressor = std.compress.flate.Decompress.init(&file_reader.interface, .gzip, &inflate_window);
            var tmp_dir = try cwd.openDir(io, tmp_root, .{ .iterate = true });
            defer tmp_dir.close(io);
            std.tar.extract(io, tmp_dir, &decompressor.reader, .{ .strip_components = 1 }) catch return Error.ArchiveExtractFailed;
        }
        if (eng.isCancelled()) return error.Canceled;
        cwd.deleteTree(io, runtime_dir) catch {};
        try cwd.rename(tmp_root, cwd, runtime_dir, io);
    }

    if (builtin.os.tag != .windows) {
        const bin_rel_dirs = [_][]const u8{ "bin", "Contents/Home/bin", "jre.bundle/Contents/Home/bin" };
        for (bin_rel_dirs) |sub| {
            const bin_dir_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ runtime_dir, sub });
            var bin_dir = cwd.openDir(io, bin_dir_path, .{ .iterate = true }) catch continue;
            defer bin_dir.close(io);
            var bit = bin_dir.iterate();
            while (bit.next(io) catch null) |ent| {
                if (ent.kind != .file) continue;
                var bf = bin_dir.openFile(io, ent.name, .{ .mode = .read_only }) catch continue;
                defer bf.close(io);
                bf.setPermissions(io, .fromMode(0o755)) catch {};
            }
        }
    }

    const stamped = try std.fmt.allocPrint(a, "major={d}\n{s}", .{ java_info.majorVersion, expected_sha256 });
    try http.writeFileAtomic(a, io, stamp_path, stamped);

    eng.emitStage("Adoptium Java runtime ready");
    return findInstalledExecutable(eng.allocator, io, eng.root_dir, java_info);
}

fn isSafeRelativeSymlinkTarget(link_rel_path: []const u8, target: []const u8) bool {
    if (target.len == 0) return false;
    if (std.mem.indexOfScalar(u8, target, 0) != null) return false;
    if (target[0] == '/' or target[0] == '\\') return false;
    if (target.len >= 2 and std.ascii.isAlphabetic(target[0]) and target[1] == ':') return false;
    if (std.Io.Dir.path.isAbsolute(target)) return false;

    var depth: isize = 0;
    if (std.Io.Dir.path.dirname(link_rel_path)) |parent| {
        var pit = std.mem.tokenizeAny(u8, parent, "/\\");
        while (pit.next()) |seg| {
            if (std.mem.eql(u8, seg, ".")) continue;
            if (std.mem.eql(u8, seg, "..")) return false;
            depth += 1;
        }
    }

    var tit = std.mem.tokenizeAny(u8, target, "/\\");
    while (tit.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            depth -= 1;
            if (depth < 0) return false;
        } else {
            depth += 1;
        }
    }
    return true;
}

fn onDownloadProgress(completed: usize, total: usize, label: []const u8, userdata: ?*anyopaque) void {
    const eng: *const engine_mod.Engine = @ptrCast(@alignCast(userdata orelse return));
    eng.emit(.{
        .type = .progress,
        .current = completed,
        .total = total,
        .text = label,
    });
}

pub fn ensureRuntime(
    eng: *engine_mod.Engine,
    java_info: mojang.JavaVersionInfo,
) !?[]u8 {
    var comp_buf: [64]u8 = undefined;
    const component = resolveComponent(&comp_buf, java_info);
    if (!mojang.isSafeVersionId(component)) return mojang.Error.UnsafePath;
    if (eng.isCancelled()) return error.Canceled;

    const io = eng.io();

    var arena: std.heap.ArenaAllocator = .init(eng.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const runtime_dir = try std.fmt.allocPrint(a, "{s}/runtimes/{s}", .{ eng.root_dir, component });
    const stamp_path = try std.fmt.allocPrint(a, "{s}/.zigniter-stamp", .{runtime_dir});

    if (findInstalledExecutable(eng.allocator, io, eng.root_dir, java_info)) |exe_path| {
        return exe_path;
    }

    var stage_buf: [160]u8 = undefined;
    const check_msg = try std.fmt.bufPrint(
        &stage_buf,
        "Checking Java {d} runtime ({s})",
        .{ java_info.majorVersion, component },
    );
    eng.emitStage(check_msg);

    if (platformCandidates().len == 0) {
        if (findSystemJava(eng.allocator, io, eng.environ_map, java_info.majorVersion)) |sys_java| {
            eng.emitStage("Using matching system Java installation");
            return sys_java;
        }
        return try installFromAdoptium(eng, a, java_info, component, runtime_dir, stamp_path);
    }

    const all_raw = http.fetchBytesWithCancel(a, io, ALL_RUNTIMES_URL, &eng.cancelled) catch |err| {
        if (err == error.Canceled or eng.isCancelled()) return error.Canceled;
        if (findSystemJava(eng.allocator, io, eng.environ_map, java_info.majorVersion)) |sys_java| {
            eng.emitStage("Using matching system Java installation (offline fallback)");
            return sys_java;
        }
        return err;
    };
    if (eng.isCancelled()) return error.Canceled;

    const all_parsed = try std.json.parseFromSlice(std.json.Value, a, all_raw, .{});

    const rt_info = findRuntimeInAllJson(all_parsed.value, component) orelse {
        if (findSystemJava(eng.allocator, io, eng.environ_map, java_info.majorVersion)) |sys_java| {
            eng.emitStage("Using matching system Java installation");
            return sys_java;
        }
        return try installFromAdoptium(eng, a, java_info, component, runtime_dir, stamp_path);
    };

    const manifest_path = try std.fmt.allocPrint(a, "{s}/manifest.json", .{runtime_dir});
    var man_raw_opt: ?[]const u8 = null;
    if (std.Io.Dir.cwd().readFileAlloc(io, manifest_path, a, .limited(32 * 1024 * 1024))) |cached| {
        if (mojang.verifySha1(cached, rt_info.sha1)) {
            man_raw_opt = cached;
        }
    } else |_| {}

    const man_raw = man_raw_opt orelse blk: {
        const downloaded = http.fetchBytesWithCancel(a, io, rt_info.url, &eng.cancelled) catch |err| {
            if (err == error.Canceled or err == error.OutOfMemory or eng.isCancelled()) {
                return if (eng.isCancelled()) error.Canceled else err;
            }
            if (findSystemJava(eng.allocator, io, eng.environ_map, java_info.majorVersion)) |sys_java| {
                eng.emitStage("Using matching system Java installation (runtime manifest unavailable)");
                return sys_java;
            }
            return err;
        };
        if (!mojang.verifySha1(downloaded, rt_info.sha1)) return mojang.Error.Sha1Mismatch;
        try http.writeFileAtomic(a, io, manifest_path, downloaded);
        break :blk downloaded;
    };

    const man_parsed = try std.json.parseFromSlice(std.json.Value, a, man_raw, .{});
    if (man_parsed.value != .object) return Error.InvalidRuntimeManifest;
    const files_val = man_parsed.value.object.get("files") orelse return Error.InvalidRuntimeManifest;
    if (files_val != .object) return Error.InvalidRuntimeManifest;

    var tasks: std.ArrayList(downloader.Task) = .empty;
    var exec_paths: std.ArrayList([]const u8) = .empty;
    var symlinks: std.ArrayList(SymlinkTask) = .empty;

    const cwd = std.Io.Dir.cwd();
    var it = files_val.object.iterator();
    while (it.next()) |kv| {
        const rel_path = kv.key_ptr.*;
        if (!mojang.isSafeRelativePath(rel_path)) continue;

        const entry_val = kv.value_ptr.*;
        if (entry_val != .object) continue;

        const type_v = entry_val.object.get("type") orelse continue;
        if (type_v != .string) continue;

        const full_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ runtime_dir, rel_path });

        if (std.mem.eql(u8, type_v.string, "directory")) {
            try cwd.createDirPath(io, full_path);
        } else if (std.mem.eql(u8, type_v.string, "file")) {
            const dls_v = entry_val.object.get("downloads") orelse continue;
            if (dls_v != .object) continue;
            const raw_v = dls_v.object.get("raw") orelse continue;
            if (raw_v != .object) continue;

            const url_v = raw_v.object.get("url") orelse continue;
            const sha1_v = raw_v.object.get("sha1") orelse continue;
            const size_v = raw_v.object.get("size") orelse continue;
            if (url_v != .string or sha1_v != .string or size_v != .integer or size_v.integer < 0) continue;

            try tasks.append(a, .{
                .url = url_v.string,
                .dest_path = full_path,
                .sha1 = sha1_v.string,
                .size = @intCast(size_v.integer),
            });

            if (entry_val.object.get("executable")) |ex_v| {
                if (ex_v == .bool and ex_v.bool) {
                    try exec_paths.append(a, full_path);
                }
            }
        } else if (std.mem.eql(u8, type_v.string, "link")) {
            const target_v = entry_val.object.get("target") orelse continue;
            if (target_v == .string and isSafeRelativeSymlinkTarget(rel_path, target_v.string)) {
                try symlinks.append(a, .{
                    .path = full_path,
                    .target = target_v.string,
                });
            }
        }
    }

    var dl_buf: [192]u8 = undefined;
    const dl_msg = try std.fmt.bufPrint(
        &dl_buf,
        "Preparing Java {s} ({s}): {d} files",
        .{ rt_info.version_name, rt_info.platform_key, tasks.items.len },
    );
    eng.emitStage(dl_msg);

    const stats = try downloader.downloadAll(eng.allocator, io, tasks.items, .{
        .concurrency = eng.max_concurrent_downloads,
        .on_progress = onDownloadProgress,
        .userdata = eng,
        .cancel_flag = &eng.cancelled,
    });

    if (builtin.os.tag != .windows) {
        for (exec_paths.items) |ep| {
            var f = cwd.openFile(io, ep, .{ .mode = .read_only }) catch continue;
            defer f.close(io);
            f.setPermissions(io, .fromMode(0o755)) catch {};
        }

        for (symlinks.items) |sym| {
            if (std.Io.Dir.path.dirname(sym.path)) |dir| {
                cwd.createDirPath(io, dir) catch {};
            }
            cwd.deleteFile(io, sym.path) catch {};
            cwd.symLink(io, sym.target, sym.path, .{}) catch {};
        }
    }

    const stamped = try std.fmt.allocPrint(a, "major={d}\n{s}", .{ java_info.majorVersion, rt_info.sha1 });
    try http.writeFileAtomic(a, io, stamp_path, stamped);

    var done_buf: [192]u8 = undefined;
    const mb = @as(f64, @floatFromInt(stats.bytes_downloaded)) / (1024.0 * 1024.0);
    const done_msg = try std.fmt.bufPrint(
        &done_buf,
        "Java {s} ready: {d} downloaded ({d:.1} MB), {d} verified",
        .{ rt_info.version_name, stats.downloaded, mb, stats.skipped },
    );
    eng.emitStage(done_msg);

    return findInstalledExecutable(eng.allocator, io, eng.root_dir, java_info);
}

test "parseJavaVersionOutput parses Java 8, 17, 21 and 25 even with JAVA_TOOL_OPTIONS" {
    try std.testing.expectEqual(@as(?u32, 8), parseJavaVersionOutput("java version \"1.8.0_402\"\n"));
    try std.testing.expectEqual(@as(?u32, 17), parseJavaVersionOutput("openjdk version \"17.0.12\" 2024-07-16\n"));
    try std.testing.expectEqual(@as(?u32, 21), parseJavaVersionOutput("openjdk version \"21.0.5+11\" 2024-10-15\n"));
    try std.testing.expectEqual(@as(?u32, 25), parseJavaVersionOutput("openjdk version \"25\" 2025-09-16\n"));
    try std.testing.expectEqual(@as(?u32, 21), parseJavaVersionOutput(
        "Picked up JAVA_TOOL_OPTIONS: \"-Dfile.encoding=UTF-8\"\nopenjdk version \"21.0.4\" 2024-07-16\n",
    ));
}

test "verifySha256 validates hex digest" {
    try std.testing.expect(verifySha256("hello", "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"));
    try std.testing.expect(!verifySha256("hello", "0000000000000000000000000000000000000000000000000000000000000000"));
}

test "findRuntimeInAllJson parses component metadata" {
    const sample =
        \\{
        \\  "windows-x64": {
        \\    "jre-legacy": [
        \\      {
        \\        "manifest": { "sha1": "0123456789abcdef0123456789abcdef01234567", "size": 100, "url": "https://example.com/manifest.json" },
        \\        "version": { "name": "8u51" }
        \\      }
        \\    ]
        \\  },
        \\  "linux": {
        \\    "jre-legacy": [
        \\      {
        \\        "manifest": { "sha1": "0123456789abcdef0123456789abcdef01234567", "size": 100, "url": "https://example.com/manifest.json" },
        \\        "version": { "name": "8u202" }
        \\      }
        \\    ]
        \\  },
        \\  "mac-os": {
        \\    "jre-legacy": [
        \\      {
        \\        "manifest": { "sha1": "0123456789abcdef0123456789abcdef01234567", "size": 100, "url": "https://example.com/manifest.json" },
        \\        "version": { "name": "8u74" }
        \\      }
        \\    ]
        \\  }
        \\}
    ;

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, sample, .{});
    defer parsed.deinit();

    const info = findRuntimeInAllJson(parsed.value, "jre-legacy");
    if (platformCandidates().len > 0) {
        try std.testing.expect(info != null);
    }
}

test "findInstalledExecutable requires completed .zigniter-stamp" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const cwd = std.Io.Dir.cwd();
    const root = ".zig-cache/test-java-stamp";
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};

    const exe_rel = if (builtin.os.tag == .windows)
        "runtimes/jre-legacy/bin/java.exe"
    else
        "runtimes/jre-legacy/bin/java";
    const exe_full = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, exe_rel });
    defer a.free(exe_full);
    if (std.Io.Dir.path.dirname(exe_full)) |dir| {
        try cwd.createDirPath(io, dir);
    }
    try cwd.writeFile(io, .{ .sub_path = exe_full, .data = "" });

    const info: mojang.JavaVersionInfo = .{ .component = "jre-legacy", .majorVersion = 8 };
    try std.testing.expect(findInstalledExecutable(a, io, root, info) == null);

    const stamp_path = try std.fmt.allocPrint(a, "{s}/runtimes/jre-legacy/.zigniter-stamp", .{root});
    defer a.free(stamp_path);
    try cwd.writeFile(io, .{ .sub_path = stamp_path, .data = "0123456789abcdef0123456789abcdef01234567" });

    const found = findInstalledExecutable(a, io, root, info) orelse return error.TestUnexpectedResult;
    a.free(found);

    try cwd.writeFile(io, .{ .sub_path = stamp_path, .data = "major=17\nsha1" });
    try std.testing.expect(findInstalledExecutable(a, io, root, info) == null);
    try cwd.writeFile(io, .{ .sub_path = stamp_path, .data = "major=8\nsha1" });
    const found_new_stamp = findInstalledExecutable(a, io, root, info) orelse return error.TestUnexpectedResult;
    a.free(found_new_stamp);
}

test "safe relative symlink targets stay within runtime root" {
    try std.testing.expect(isSafeRelativeSymlinkTarget("bin/java", "../lib/jvm.so"));
    try std.testing.expect(isSafeRelativeSymlinkTarget("lib/a", "b"));
    try std.testing.expect(!isSafeRelativeSymlinkTarget("bin/java", "../../outside"));
}

test "resolveComponent maps majorVersion when component is omitted" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("jre-legacy", resolveComponent(&buf, .{}));
    try std.testing.expectEqualStrings("java-runtime-delta", resolveComponent(&buf, .{ .majorVersion = 21 }));
    try std.testing.expectEqualStrings("temurin-11", resolveComponent(&buf, .{ .majorVersion = 11 }));
    try std.testing.expectEqualStrings("custom-rt", resolveComponent(&buf, .{ .component = "custom-rt", .majorVersion = 21 }));
}
