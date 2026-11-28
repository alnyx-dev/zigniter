const std = @import("std");
const http = @import("http.zig");
const mojang = @import("mojang.zig");

pub const Task = struct {
    url: []const u8,
    dest_path: []const u8,
    sha1: ?[]const u8 = null,
    size: ?u64 = null,
};

pub const ProgressCallback = *const fn (completed: usize, total: usize, label: []const u8, userdata: ?*anyopaque) void;

pub const FailureCallback = *const fn (task: Task, err: anyerror, userdata: ?*anyopaque) void;

pub const Options = struct {
    concurrency: u32 = 16,
    on_progress: ?ProgressCallback = null,
    on_failure: ?FailureCallback = null,
    userdata: ?*anyopaque = null,
    cancel_flag: ?*const std.atomic.Value(bool) = null,
};

pub const Stats = struct {
    total: usize,
    downloaded: usize,
    skipped: usize,
    bytes_downloaded: u64,
};

pub const DownloadError = error{
    SizeMismatch,
    MissingLocalArtifact,
};

pub fn verifyFileSha1(io: std.Io, path: []const u8, expected_sha1: []const u8, expected_size: ?u64) bool {
    if (expected_sha1.len != 40) return false;

    const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch return false;
    defer file.close(io);

    if (expected_size) |sz| {
        const actual_len = file.length(io) catch return false;
        if (actual_len != sz) return false;
    }

    var read_buf: [8192]u8 = undefined;
    var fr = file.reader(io, &read_buf);
    const reader = &fr.interface;

    var hasher = std.crypto.hash.Sha1.init(.{});
    while (true) {
        var chunk: [8192]u8 = undefined;
        const n = reader.readSliceShort(&chunk) catch return false;
        if (n == 0) break;
        hasher.update(chunk[0..n]);
    }

    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    const actual_hex = std.fmt.bytesToHex(digest, .lower);
    return std.ascii.eqlIgnoreCase(&actual_hex, expected_sha1);
}

const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    tasks: []const Task,
    next_idx: std.atomic.Value(usize),
    completed: usize,
    downloaded: std.atomic.Value(usize),
    skipped: std.atomic.Value(usize),
    bytes_downloaded: u64,
    failed: std.atomic.Value(bool),
    abort_flag: std.atomic.Value(bool),
    mutex: std.Io.Mutex,
    first_err: ?anyerror,
    failed_task: ?Task,
    on_progress: ?ProgressCallback,
    userdata: ?*anyopaque,
    cancel_flag: ?*const std.atomic.Value(bool),

    fn isCancelled(self: *const Context) bool {
        if (self.cancel_flag) |flag| {
            return flag.load(.acquire);
        }
        return false;
    }

    fn shouldAbort(self: *const Context) bool {
        return self.isCancelled() or self.abort_flag.load(.acquire);
    }

    fn setError(self: *Context, err: anyerror, task: ?Task) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.first_err == null) {
            self.first_err = err;
            self.failed_task = task;
        }
        self.abort_flag.store(true, .release);
        self.failed.store(true, .release);
    }

    fn addBytesDownloaded(self: *Context, bytes: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.bytes_downloaded += bytes;
    }

    fn reportProgress(self: *Context, label: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.completed += 1;
        if (self.on_progress) |cb| {
            cb(self.completed, self.tasks.len, label, self.userdata);
        }
    }
};

fn verifyTask(io: std.Io, task: Task) bool {
    if (task.sha1) |sha1| return verifyFileSha1(io, task.dest_path, sha1, task.size);
    const file = std.Io.Dir.cwd().openFile(io, task.dest_path, .{}) catch return false;
    defer file.close(io);
    const stat = file.stat(io) catch return false;
    return stat.kind == .file and (task.size == null or stat.size == task.size.?);
}

fn sleepAbortable(ctx: *const Context, total_ms: usize) void {
    const slices = @max(total_ms / 50, 1);
    for (0..slices) |_| {
        if (ctx.shouldAbort()) return;
        std.Io.sleep(ctx.io, .fromMilliseconds(50), .awake) catch {};
    }
}

fn processTask(ctx: *Context, client: *std.http.Client, task: Task) !void {
    if (ctx.shouldAbort()) return error.Canceled;

    if (verifyTask(ctx.io, task)) {
        _ = ctx.skipped.fetchAdd(1, .monotonic);
        return;
    }

    if (task.url.len == 0) return DownloadError.MissingLocalArtifact;

    const cwd = std.Io.Dir.cwd();
    var rand_bytes: [4]u8 = undefined;
    ctx.io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);

    const tmp_path = try std.fmt.allocPrint(ctx.allocator, "{s}.{s}.tmp", .{ task.dest_path, &rand_hex });
    defer ctx.allocator.free(tmp_path);
    defer cwd.deleteFile(ctx.io, tmp_path) catch {};

    var attempt: usize = 0;
    var downloaded_bytes: u64 = 0;
    while (true) {
        if (ctx.shouldAbort()) return error.Canceled;

        const dl_res = http.downloadFileSha1WithOptions(
            client,
            ctx.io,
            task.url,
            tmp_path,
            .{
                .cancel_flag = ctx.cancel_flag,
                .abort_flag = &ctx.abort_flag,
            },
        ) catch |err| {
            if (err == error.Canceled or err == http.HttpError.NotRetryableStatus or err == http.HttpError.DiskWriteFailed) return err;
            attempt += 1;
            if (attempt >= 3) return err;
            sleepAbortable(ctx, 200 * attempt);
            continue;
        };

        const actual_hex = std.fmt.bytesToHex(dl_res.sha1, .lower);
        if (task.sha1 != null and !std.ascii.eqlIgnoreCase(&actual_hex, task.sha1.?)) {
            cwd.deleteFile(ctx.io, tmp_path) catch {};
            attempt += 1;
            if (attempt >= 3) return mojang.Error.Sha1Mismatch;
            sleepAbortable(ctx, 200 * attempt);
            continue;
        }

        if (task.size) |expected_sz| {
            if (dl_res.bytes != expected_sz) {
                cwd.deleteFile(ctx.io, tmp_path) catch {};
                attempt += 1;
                if (attempt >= 3) return DownloadError.SizeMismatch;
                sleepAbortable(ctx, 200 * attempt);
                continue;
            }
        }

        downloaded_bytes = dl_res.bytes;
        break;
    }

    try cwd.rename(tmp_path, cwd, task.dest_path, ctx.io);

    ctx.addBytesDownloaded(downloaded_bytes);
    _ = ctx.downloaded.fetchAdd(1, .monotonic);
}

fn worker(ctx: *Context) void {
    var client: std.http.Client = .{
        .allocator = ctx.allocator,
        .io = ctx.io,
    };
    defer client.deinit();

    while (!ctx.failed.load(.acquire)) {
        if (ctx.isCancelled()) {
            ctx.setError(error.Canceled, null);
            return;
        }

        const idx = ctx.next_idx.fetchAdd(1, .monotonic);
        if (idx >= ctx.tasks.len) break;

        const task = ctx.tasks[idx];
        processTask(ctx, &client, task) catch |err| {
            ctx.setError(err, task);
            return;
        };

        const name = std.Io.Dir.path.basename(task.dest_path);
        ctx.reportProgress(name);
    }
}

pub fn downloadAll(
    allocator: std.mem.Allocator,
    io: std.Io,
    tasks: []const Task,
    opts: Options,
) !Stats {
    if (opts.cancel_flag) |flag| {
        if (flag.load(.acquire)) return error.Canceled;
    }
    if (tasks.len == 0) {
        return .{ .total = 0, .downloaded = 0, .skipped = 0, .bytes_downloaded = 0 };
    }

    for (tasks) |task| {
        const sha1 = task.sha1 orelse continue;
        if (sha1.len != 40) {
            if (opts.on_failure) |callback| callback(task, mojang.Error.Sha1Mismatch, opts.userdata);
            return mojang.Error.Sha1Mismatch;
        }
        for (sha1) |c| {
            if (!std.ascii.isHex(c)) {
                if (opts.on_failure) |callback| callback(task, mojang.Error.Sha1Mismatch, opts.userdata);
                return mojang.Error.Sha1Mismatch;
            }
        }
    }

    var ctx: Context = .{
        .allocator = allocator,
        .io = io,
        .tasks = tasks,
        .next_idx = .init(0),
        .completed = 0,
        .downloaded = .init(0),
        .skipped = .init(0),
        .bytes_downloaded = 0,
        .failed = .init(false),
        .abort_flag = .init(false),
        .mutex = .init,
        .first_err = null,
        .failed_task = null,
        .on_progress = opts.on_progress,
        .userdata = opts.userdata,
        .cancel_flag = opts.cancel_flag,
    };

    const conc = if (opts.concurrency == 0) 16 else opts.concurrency;
    const workers = @min(conc, tasks.len);
    var group: std.Io.Group = .init;
    defer group.cancel(io);

    for (0..workers) |_| {
        group.async(io, worker, .{&ctx});
    }

    try group.await(io);

    if (ctx.first_err) |err| {
        if (opts.on_failure) |callback| {
            if (ctx.failed_task) |task| callback(task, err, opts.userdata);
        }
        return err;
    }

    return .{
        .total = tasks.len,
        .downloaded = ctx.downloaded.load(.acquire),
        .skipped = ctx.skipped.load(.acquire),
        .bytes_downloaded = ctx.bytes_downloaded,
    };
}

test "downloadAll handles empty tasks and pre-canceled flag" {
    const empty_stats = try downloadAll(std.testing.allocator, std.testing.io, &.{}, .{});
    try std.testing.expectEqual(@as(usize, 0), empty_stats.total);

    var flag = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Canceled, downloadAll(std.testing.allocator, std.testing.io, &.{}, .{
        .cancel_flag = &flag,
    }));
}

test "verifyFileSha1 checks both hash and expected size" {
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    const path = ".zig-cache/test-sha1.txt";
    cwd.createDirPath(io, ".zig-cache") catch {};
    try cwd.writeFile(io, .{ .sub_path = path, .data = "hello" });
    defer cwd.deleteFile(io, path) catch {};

    const sha1_hello = "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d";
    try std.testing.expect(verifyFileSha1(io, path, sha1_hello, 5));
    try std.testing.expect(!verifyFileSha1(io, path, sha1_hello, 6));
    try std.testing.expect(!verifyFileSha1(io, path, "0000000000000000000000000000000000000000", 5));
}

test "local artifacts can be verified without a checksum or network URL" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "generated.jar", .data = "valid" });
    const path = try tmp.dir.realPathFileAlloc(io, "generated.jar", a);
    defer a.free(path);
    const stats = try downloadAll(a, io, &.{.{ .url = "", .dest_path = path, .size = 5 }}, .{});
    try std.testing.expectEqual(@as(usize, 1), stats.skipped);
    try std.testing.expectError(error.MissingLocalArtifact, downloadAll(a, io, &.{.{
        .url = "",
        .dest_path = path,
        .size = 6,
    }}, .{}));
}
