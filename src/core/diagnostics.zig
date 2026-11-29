const std = @import("std");

pub const CrashCategory = enum {
    java_version_mismatch,
    out_of_memory,
    mod_dependency_error,
    mixin_error,
    opengl_driver_error,
    missing_class_or_library,
    native_library_error,
    jvm_argument_error,
    unknown,
};

pub const CrashDiagnosis = struct {
    exit_code: i32,
    category: CrashCategory,
    summary: []const u8,
    suggestion: []const u8,
    crash_report_path: ?[]const u8 = null,
    evidence: ?[]const u8 = null,
};

pub const LogRing = struct {
    pub const max_lines = 128;
    const max_line_bytes = 1024;

    allocator: std.mem.Allocator,
    lines: [max_lines]?[]u8 = @splat(null),
    head: usize = 0,
    count: usize = 0,

    pub fn init(allocator: std.mem.Allocator) LogRing {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *LogRing) void {
        for (&self.lines) |*slot| {
            if (slot.*) |line| {
                self.allocator.free(line);
                slot.* = null;
            }
        }
        self.head = 0;
        self.count = 0;
    }

    pub fn push(self: *LogRing, raw_line: []const u8) void {
        const len = utf8PrefixLen(raw_line, max_line_bytes);
        const copy = self.allocator.dupe(u8, raw_line[0..len]) catch return;
        if (self.lines[self.head]) |old| {
            self.allocator.free(old);
        }
        self.lines[self.head] = copy;
        self.head = (self.head + 1) % max_lines;
        if (self.count < max_lines) self.count += 1;
    }

    pub fn joinAlloc(self: *const LogRing, a: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        if (self.count == 0) return try out.toOwnedSlice(a);

        const start = if (self.count == max_lines) self.head else 0;
        for (0..self.count) |offset| {
            const idx = (start + offset) % max_lines;
            const line = self.lines[idx] orelse continue;
            if (out.items.len > 0) try out.append(a, '\n');
            try out.appendSlice(a, line);
        }
        return try out.toOwnedSlice(a);
    }
};

fn utf8PrefixLen(text: []const u8, max_bytes: usize) usize {
    if (text.len <= max_bytes) return text.len;
    var i = max_bytes;
    while (i > 0 and (text[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

fn findMatchingLine(text: []const u8, needles: []const []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| {
        for (needles) |needle| {
            if (std.mem.indexOf(u8, line, needle) != null) {
                const trimmed = std.mem.trim(u8, line, " \t");
                const len = utf8PrefixLen(trimmed, 300);
                return trimmed[0..len];
            }
        }
    }
    return null;
}

fn findLastInterestingLine(text: []const u8) ?[]const u8 {
    var last_err: ?[]const u8 = null;
    var last_nonempty: ?[]const u8 = null;
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) continue;
        last_nonempty = trimmed;
        if (std.mem.indexOf(u8, trimmed, "Exception") != null or
            std.mem.indexOf(u8, trimmed, "Error") != null or
            std.mem.indexOf(u8, trimmed, "FATAL") != null or
            std.mem.indexOf(u8, trimmed, "ERROR") != null or
            std.mem.indexOf(u8, trimmed, "Caused by:") != null)
        {
            last_err = trimmed;
        }
    }
    const chosen = last_err orelse last_nonempty orelse return null;
    return chosen[0..utf8PrefixLen(chosen, 300)];
}

pub fn analyzeText(
    a: std.mem.Allocator,
    text: []const u8,
    exit_code: i32,
    crash_report_path: ?[]const u8,
    ram_mb: u32,
) !CrashDiagnosis {
    if (findMatchingLine(text, &.{
        "UnsupportedClassVersionError",
        "compiled by a more recent version of the Java Runtime",
        "class file version",
    })) |ev| {
        return .{
            .exit_code = exit_code,
            .category = .java_version_mismatch,
            .summary = "The selected Java runtime version is incompatible with the game or installed mods.",
            .suggestion = "Select a matching Java major version via --java (or update mods built for a newer Java).",
            .crash_report_path = crash_report_path,
            .evidence = ev,
        };
    }

    if (findMatchingLine(text, &.{
        "java.lang.OutOfMemoryError",
        "Java heap space",
        "Metaspace",
        "GC overhead limit exceeded",
    })) |ev| {
        const next_ram = if (ram_mb > 0) @min(ram_mb * 2, 16384) else 6144;
        const suggestion = try std.fmt.allocPrint(
            a,
            "Increase maximum JVM heap memory (for example --ram {d}) or reduce shader/mod memory usage.",
            .{next_ram},
        );
        return .{
            .exit_code = exit_code,
            .category = .out_of_memory,
            .summary = "Minecraft ran out of JVM memory.",
            .suggestion = suggestion,
            .crash_report_path = crash_report_path,
            .evidence = ev,
        };
    }

    if (findMatchingLine(text, &.{
        "ModResolutionException",
        "Missing or unsupported mandatory dependencies",
        "MissingOrUnsupportedMandatoryDependency",
        "Could not find required mod",
        "Incompatible mods found",
        "ModLoadingException",
        "Requires mod ",
    })) |ev| {
        return .{
            .exit_code = exit_code,
            .category = .mod_dependency_error,
            .summary = "A mod dependency is missing, incompatible, or failed to load.",
            .suggestion = "Verify installed mods and versions match your Minecraft version and mod loader.",
            .crash_report_path = crash_report_path,
            .evidence = ev,
        };
    }

    if (findMatchingLine(text, &.{
        "MixinApplyError",
        "MixinTransformerError",
        "Mixin prepare failed",
        "Critical injection failure",
    })) |ev| {
        return .{
            .exit_code = exit_code,
            .category = .mixin_error,
            .summary = "A mod Mixin failed to apply during class transformation.",
            .suggestion = "Check for mod version mismatches or conflicting mods touching the same game classes.",
            .crash_report_path = crash_report_path,
            .evidence = ev,
        };
    }

    if (findMatchingLine(text, &.{
        "Pixel format not accelerated",
        "GLFW error",
        "Failed to create window",
        "GLXBadFBConfig",
        "org.lwjgl.LWJGLException",
    })) |ev| {
        return .{
            .exit_code = exit_code,
            .category = .opengl_driver_error,
            .summary = "Graphics/OpenGL initialization failed.",
            .suggestion = "Update GPU drivers, ensure a graphical display is available, or disable Forge splash screen (config/splash.properties).",
            .crash_report_path = crash_report_path,
            .evidence = ev,
        };
    }

    if (findMatchingLine(text, &.{
        "UnsatisfiedLinkError",
        "Failed to load native library",
        "no lwjgl in java.library.path",
    })) |ev| {
        return .{
            .exit_code = exit_code,
            .category = .native_library_error,
            .summary = "A required native library could not be loaded.",
            .suggestion = "Re-prepare the version without --offline so native libraries are re-extracted for this platform.",
            .crash_report_path = crash_report_path,
            .evidence = ev,
        };
    }

    if (findMatchingLine(text, &.{
        "Could not find or load main class",
        "NoClassDefFoundError",
        "ClassNotFoundException",
    })) |ev| {
        return .{
            .exit_code = exit_code,
            .category = .missing_class_or_library,
            .summary = "A required Java class or game library could not be found.",
            .suggestion = "Re-prepare the version without --offline to re-verify libraries and version metadata.",
            .crash_report_path = crash_report_path,
            .evidence = ev,
        };
    }

    if (findMatchingLine(text, &.{
        "Unrecognized option:",
        "Unrecognized VM option",
        "Could not create the Java Virtual Machine",
    })) |ev| {
        return .{
            .exit_code = exit_code,
            .category = .jvm_argument_error,
            .summary = "The JVM rejected one or more launch options.",
            .suggestion = "Review custom --jvm-arg flags for compatibility with the active Java version.",
            .crash_report_path = crash_report_path,
            .evidence = ev,
        };
    }

    const last_line = findLastInterestingLine(text);
    const summary = try std.fmt.allocPrint(a, "Game process terminated unexpectedly with exit code {d}.", .{exit_code});
    return .{
        .exit_code = exit_code,
        .category = .unknown,
        .summary = summary,
        .suggestion = if (crash_report_path != null)
            "Inspect the generated crash report file and recent game logs for full stack traces."
        else
            "Inspect recent game logs or logs/latest.log inside the instance directory.",
        .crash_report_path = crash_report_path,
        .evidence = last_line,
    };
}

pub fn findLatestCrashReport(
    a: std.mem.Allocator,
    io: std.Io,
    instance_dir: []const u8,
    launch_start_sec: i64,
) ?[]const u8 {
    const dir_path = std.fmt.allocPrint(a, "{s}/crash-reports", .{instance_dir}) catch return null;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var best_name: ?[]const u8 = null;
    var best_mtime: i64 = std.math.minInt(i64);

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".txt")) continue;

        const file = dir.openFile(io, entry.name, .{ .mode = .read_only }) catch continue;
        const stat = file.stat(io) catch {
            file.close(io);
            continue;
        };
        file.close(io);

        const mtime_sec = stat.mtime.toSeconds();
        if (mtime_sec + 2 < launch_start_sec) continue;

        const better = best_name == null or
            mtime_sec > best_mtime or
            (mtime_sec == best_mtime and std.mem.order(u8, entry.name, best_name.?) == .gt);
        if (better) {
            best_mtime = mtime_sec;
            best_name = a.dupe(u8, entry.name) catch continue;
        }
    }

    const name = best_name orelse return null;
    return std.fmt.allocPrint(a, "{s}/{s}", .{ dir_path, name }) catch null;
}

pub fn diagnoseLaunchFailure(
    a: std.mem.Allocator,
    io: std.Io,
    instance_dir: []const u8,
    exit_code: i32,
    ram_mb: u32,
    launch_start_sec: i64,
    ring: *const LogRing,
) !CrashDiagnosis {
    const report_path = findLatestCrashReport(a, io, instance_dir, launch_start_sec);

    var combined: std.ArrayList(u8) = .empty;
    if (report_path) |rp| {
        if (std.Io.Dir.cwd().readFileAlloc(io, rp, a, .limited(256 * 1024))) |report_text| {
            try combined.appendSlice(a, report_text);
            try combined.append(a, '\n');
        } else |_| {}
    }

    const ring_text = try ring.joinAlloc(a);
    try combined.appendSlice(a, ring_text);

    if (combined.items.len == 0) {
        const log_path = try std.fmt.allocPrint(a, "{s}/logs/latest.log", .{instance_dir});
        if (std.Io.Dir.cwd().readFileAlloc(io, log_path, a, .limited(256 * 1024))) |log_text| {
            const tail_start = if (log_text.len > 32 * 1024) log_text.len - 32 * 1024 else 0;
            try combined.appendSlice(a, log_text[tail_start..]);
        } else |_| {}
    }

    return try analyzeText(a, combined.items, exit_code, report_path, ram_mb);
}

pub fn formatJson(a: std.mem.Allocator, diag: CrashDiagnosis) ![]u8 {
    return try std.json.Stringify.valueAlloc(a, .{
        .exit_code = diag.exit_code,
        .category = @tagName(diag.category),
        .summary = diag.summary,
        .suggestion = diag.suggestion,
        .crash_report_path = diag.crash_report_path,
        .evidence = diag.evidence,
    }, .{ .emit_null_optional_fields = false });
}

test "LogRing wraps cleanly without leaking allocations" {
    const a = std.testing.allocator;
    var ring = LogRing.init(a);
    defer ring.deinit();

    for (0..LogRing.max_lines + 15) |i| {
        var buf: [32]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "line-{d}", .{i});
        ring.push(line);
    }

    const joined = try ring.joinAlloc(a);
    defer a.free(joined);
    try std.testing.expect(std.mem.startsWith(u8, joined, "line-15\n"));
    try std.testing.expect(std.mem.endsWith(u8, joined, "line-142"));
}

test "analyzeText classifies common Minecraft crash patterns" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const d1 = try analyzeText(a, "java.lang.UnsupportedClassVersionError: net/minecraft/client/main/Main has been compiled by a more recent version of the Java Runtime (class file version 65.0)", 1, null, 4096);
    try std.testing.expectEqual(CrashCategory.java_version_mismatch, d1.category);

    const d2 = try analyzeText(a, "Exception in thread \"Render thread\" java.lang.OutOfMemoryError: Java heap space", 1, null, 2048);
    try std.testing.expectEqual(CrashCategory.out_of_memory, d2.category);
    try std.testing.expect(std.mem.indexOf(u8, d2.suggestion, "4096") != null);

    const d3 = try analyzeText(a, "net.fabricmc.loader.impl.FormattedException: ModResolutionException: Mod 'sodium' requires version 0.5.0 of fabric-api", 1, null, 4096);
    try std.testing.expectEqual(CrashCategory.mod_dependency_error, d3.category);

    const d4 = try analyzeText(a, "org.spongepowered.asm.mixin.transformer.throwables.MixinTransformerError: Critical injection failure", 1, null, 4096);
    try std.testing.expectEqual(CrashCategory.mixin_error, d4.category);

    const d5 = try analyzeText(a, "[FATAL] GLFW error 65542: WGL: The driver does not appear to support OpenGL", 1, null, 4096);
    try std.testing.expectEqual(CrashCategory.opengl_driver_error, d5.category);

    const d6 = try analyzeText(a, "Unrecognized VM option 'UseZGenerational'\nError: Could not create the Java Virtual Machine.", 1, null, 4096);
    try std.testing.expectEqual(CrashCategory.jvm_argument_error, d6.category);

    const d7 = try analyzeText(a, "Loading...\nSomething unexpected happened\n", 42, "crash-reports/crash-1.txt", 4096);
    try std.testing.expectEqual(CrashCategory.unknown, d7.category);
    try std.testing.expectEqualStrings("crash-reports/crash-1.txt", d7.crash_report_path.?);
    try std.testing.expectEqualStrings("Something unexpected happened", d7.evidence.?);

    const json = try formatJson(a, d7);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"category\":\"unknown\"") != null);
}

test "findLatestCrashReport selects crash reports created at or after launch" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const inst_dir = try tmp.dir.realPathFileAlloc(io, ".", a);

    try tmp.dir.createDirPath(io, "crash-reports");
    try tmp.dir.writeFile(io, .{ .sub_path = "crash-reports/crash-2026-01-01.txt", .data = "old" });

    const now_sec = std.Io.Timestamp.now(io, .real).toSeconds();
    const found = findLatestCrashReport(a, io, inst_dir, now_sec);
    try std.testing.expect(found != null);
    try std.testing.expect(std.mem.endsWith(u8, found.?, "crash-2026-01-01.txt"));

    const none = findLatestCrashReport(a, io, inst_dir, now_sec + 3600);
    try std.testing.expect(none == null);
}
