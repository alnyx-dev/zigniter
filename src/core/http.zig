const std = @import("std");
const build_options = @import("build_options");

const user_agent = std.http.Client.Request.Headers.Value{
    .override = std.fmt.comptimePrint("Zigniter/{s}", .{build_options.version}),
};

pub const MAX_MEMORY_FETCH_BYTES: usize = 64 * 1024 * 1024;

pub const HttpError = error{
    UnexpectedStatus,
    NotRetryableStatus,
    ResponseTooLarge,
    TooManyRedirects,
    DiskWriteFailed,
};

pub const Sha256DownloadResult = struct {
    sha256: [32]u8,
    bytes: u64,
};

pub const Sha1DownloadResult = struct {
    sha1: [20]u8,
    bytes: u64,
};

pub const HashesDownloadResult = struct {
    sha1: [20]u8,
    sha512: ?[64]u8,
    bytes: u64,
};

pub const HttpResponse = struct {
    status: std.http.Status,
    body: []u8,

    pub fn deinit(self: HttpResponse, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
    }
};

pub const HeadProbeResult = struct {
    final_url: []u8,
    header_value: ?[]u8,

    pub fn deinit(self: HeadProbeResult, allocator: std.mem.Allocator) void {
        allocator.free(self.final_url);
        if (self.header_value) |v| allocator.free(v);
    }
};

pub const BytesProgressCallback = *const fn (bytes_written: u64, userdata: ?*anyopaque) void;

pub const DownloadOptions = struct {
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    abort_flag: ?*const std.atomic.Value(bool) = null,
    on_bytes: ?BytesProgressCallback = null,
    userdata: ?*anyopaque = null,
    progress_step_bytes: u64 = 256 * 1024,
};

fn classifyStatusError(status: std.http.Status) HttpError {
    const code = @backingInt(status);
    if (code >= 400 and code < 500 and code != 408 and code != 429) {
        return HttpError.NotRetryableStatus;
    }
    return HttpError.UnexpectedStatus;
}

const LimitedAllocWriter = struct {
    allocator: std.mem.Allocator,
    max_bytes: usize,
    list: std.ArrayList(u8) = .empty,
    exceeded: bool = false,
    oom: bool = false,
    writer: std.Io.Writer,

    pub fn init(allocator: std.mem.Allocator, max_bytes: usize, buffer: []u8) LimitedAllocWriter {
        return .{
            .allocator = allocator,
            .max_bytes = max_bytes,
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
                .end = 0,
            },
        };
    }

    pub fn deinit(self: *LimitedAllocWriter) void {
        self.list.deinit(self.allocator);
    }

    pub fn toOwnedSlice(self: *LimitedAllocWriter) ![]u8 {
        self.writer.flush() catch |err| {
            if (self.exceeded) return HttpError.ResponseTooLarge;
            if (self.oom) return error.OutOfMemory;
            return err;
        };
        return try self.list.toOwnedSlice(self.allocator);
    }

    fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *LimitedAllocWriter = @fieldParentPtr("writer", io_w);
        if (data.len == 0) return 0;

        var incoming: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            incoming = std.math.add(usize, incoming, slice.len) catch {
                self.exceeded = true;
                return error.WriteFailed;
            };
        }
        const pattern = data[data.len - 1];
        if (pattern.len > 0 and splat > 0) {
            const rep = std.math.mul(usize, pattern.len, splat) catch {
                self.exceeded = true;
                return error.WriteFailed;
            };
            incoming = std.math.add(usize, incoming, rep) catch {
                self.exceeded = true;
                return error.WriteFailed;
            };
        }

        const buffered = io_w.buffered();
        const available = self.max_bytes - self.list.items.len;
        if (buffered.len > available or incoming > available - buffered.len) {
            self.exceeded = true;
            return error.WriteFailed;
        }

        self.list.ensureUnusedCapacity(self.allocator, buffered.len + incoming) catch {
            self.oom = true;
            return error.WriteFailed;
        };
        self.list.appendSliceAssumeCapacity(buffered);
        io_w.end = 0;
        for (data[0 .. data.len - 1]) |slice| {
            self.list.appendSliceAssumeCapacity(slice);
        }
        if (pattern.len > 0 and splat > 0) {
            for (0..splat) |_| {
                self.list.appendSliceAssumeCapacity(pattern);
            }
        }
        return incoming;
    }
};

const CancelProgressWriter = struct {
    writer: std.Io.Writer,
    inner: *std.Io.Writer,
    opts: DownloadOptions,
    sha512: ?std.crypto.hash.sha2.Sha512 = null,
    bytes_written: u64 = 0,
    last_reported: u64 = 0,
    canceled: bool = false,
    disk_failed: bool = false,

    pub fn init(inner: *std.Io.Writer, opts: DownloadOptions, buffer: []u8) CancelProgressWriter {
        return .{
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
                .end = 0,
            },
            .inner = inner,
            .opts = opts,
        };
    }

    fn checkCancel(self: *CancelProgressWriter) bool {
        if (self.opts.cancel_flag) |flag| {
            if (flag.load(.acquire)) {
                self.canceled = true;
                return true;
            }
        }
        if (self.opts.abort_flag) |flag| {
            if (flag.load(.acquire)) {
                self.canceled = true;
                return true;
            }
        }
        return false;
    }

    fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CancelProgressWriter = @alignCast(@fieldParentPtr("writer", io_w));
        if (self.checkCancel()) return error.WriteFailed;

        const buffered = io_w.buffered();
        if (buffered.len > 0) {
            self.inner.writeAll(buffered) catch {
                self.disk_failed = true;
                return error.WriteFailed;
            };
            if (self.sha512) |*h| h.update(buffered);
            io_w.end = 0;
            self.bytes_written += buffered.len;
        }

        if (data.len == 0) return 0;

        var total: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            if (self.checkCancel()) return error.WriteFailed;
            self.inner.writeAll(slice) catch {
                self.disk_failed = true;
                return error.WriteFailed;
            };
            if (self.sha512) |*h| h.update(slice);
            total += slice.len;
        }
        const pattern = data[data.len - 1];
        if (pattern.len > 0 and splat > 0) {
            for (0..splat) |_| {
                if (self.checkCancel()) return error.WriteFailed;
                self.inner.writeAll(pattern) catch {
                    self.disk_failed = true;
                    return error.WriteFailed;
                };
                if (self.sha512) |*h| h.update(pattern);
                total += pattern.len;
            }
        }

        self.bytes_written += total;
        if (self.opts.on_bytes) |cb| {
            if (self.bytes_written - self.last_reported >= self.opts.progress_step_bytes) {
                self.last_reported = self.bytes_written;
                cb(self.bytes_written, self.opts.userdata);
            }
        }
        return total;
    }
};

pub fn downloadToFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    dest_path: []const u8,
) !Sha256DownloadResult {
    return downloadToFileWithOptions(allocator, io, url, dest_path, .{});
}

fn downloadToFileOnce(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    dest_path: []const u8,
    opts: DownloadOptions,
) !Sha256DownloadResult {
    if (opts.cancel_flag) |flag| {
        if (flag.load(.acquire)) return error.Canceled;
    }

    var client: std.http.Client = .{
        .allocator = allocator,
        .io = io,
    };
    defer client.deinit();

    const cwd = std.Io.Dir.cwd();
    if (std.Io.Dir.path.dirname(dest_path)) |dir| {
        try cwd.createDirPath(io, dir);
    }

    // On Windows the handle must close before errdefer deletes the file.
    var file = try cwd.createFile(io, dest_path, .{});
    errdefer cwd.deleteFile(io, dest_path) catch {};
    defer file.close(io);

    var write_buf: [32 * 1024]u8 = undefined;
    var file_writer = file.writer(io, &write_buf);

    var hash_buf: [32 * 1024]u8 = undefined;
    var hashed = std.Io.Writer.hashed(
        &file_writer.interface,
        std.crypto.hash.sha2.Sha256.init(.{}),
        &hash_buf,
    );

    var cpw_buf: [8192]u8 = undefined;
    var guarded = CancelProgressWriter.init(&hashed.writer, opts, &cpw_buf);

    const res = client.fetch(.{
        .location = .{ .url = url },
        .headers = .{ .user_agent = user_agent },
        .response_writer = &guarded.writer,
    }) catch |err| {
        if (guarded.canceled) return error.Canceled;
        if (guarded.disk_failed) return HttpError.DiskWriteFailed;
        return err;
    };
    if (res.status != .ok) {
        return classifyStatusError(res.status);
    }

    guarded.writer.flush() catch {
        if (guarded.canceled) return error.Canceled;
        return HttpError.DiskWriteFailed;
    };
    hashed.writer.flush() catch {
        if (guarded.canceled) return error.Canceled;
        return HttpError.DiskWriteFailed;
    };
    file_writer.interface.flush() catch return HttpError.DiskWriteFailed;

    if (opts.on_bytes) |cb| {
        if (guarded.bytes_written > guarded.last_reported) {
            cb(guarded.bytes_written, opts.userdata);
        }
    }

    var digest: [32]u8 = undefined;
    hashed.hasher.final(&digest);

    return .{
        .sha256 = digest,
        .bytes = try file.length(io),
    };
}

/// Streams an HTTP response body directly into `dest_path` while computing its
/// SHA-256 digest and honoring cancellation / byte progress callbacks.
pub fn downloadToFileWithOptions(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    dest_path: []const u8,
    opts: DownloadOptions,
) !Sha256DownloadResult {
    const retry_delays_ms = [_]i64{ 0, 200, 400 };
    for (retry_delays_ms, 0..) |delay_ms, attempt| {
        if (opts.cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Canceled;
        }
        if (delay_ms != 0) try std.Io.sleep(io, .fromMilliseconds(delay_ms), .awake);
        return downloadToFileOnce(allocator, io, url, dest_path, opts) catch |err| {
            if (opts.cancel_flag) |flag| {
                if (flag.load(.acquire)) return error.Canceled;
            }
            if (attempt + 1 == retry_delays_ms.len or !isRetryableFetchError(err)) return err;
            continue;
        };
    }
    unreachable;
}

/// Streams an HTTP response body directly into `dest_path` using an existing
/// keep-alive `std.http.Client` while computing its SHA-1 digest.
pub fn downloadFileSha1WithClient(
    client: *std.http.Client,
    io: std.Io,
    url: []const u8,
    dest_path: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !Sha1DownloadResult {
    return downloadFileSha1WithOptions(client, io, url, dest_path, .{
        .cancel_flag = cancel_flag,
    });
}

pub fn downloadFileHashesWithOptions(
    client: *std.http.Client,
    io: std.Io,
    url: []const u8,
    dest_path: []const u8,
    compute_sha512: bool,
    opts: DownloadOptions,
) !HashesDownloadResult {
    if (opts.cancel_flag) |flag| {
        if (flag.load(.acquire)) return error.Canceled;
    }
    if (opts.abort_flag) |flag| {
        if (flag.load(.acquire)) return error.Canceled;
    }

    const cwd = std.Io.Dir.cwd();
    if (std.Io.Dir.path.dirname(dest_path)) |dir| {
        try cwd.createDirPath(io, dir);
    }

    var file = try cwd.createFile(io, dest_path, .{});
    errdefer cwd.deleteFile(io, dest_path) catch {};
    defer file.close(io);

    var write_buf: [32 * 1024]u8 = undefined;
    var file_writer = file.writer(io, &write_buf);

    var hash_buf: [32 * 1024]u8 = undefined;
    var hashed = std.Io.Writer.hashed(
        &file_writer.interface,
        std.crypto.hash.Sha1.init(.{}),
        &hash_buf,
    );

    var cpw_buf: [8192]u8 = undefined;
    var guarded = CancelProgressWriter.init(&hashed.writer, opts, &cpw_buf);
    if (compute_sha512) {
        guarded.sha512 = std.crypto.hash.sha2.Sha512.init(.{});
    }

    const res = client.fetch(.{
        .location = .{ .url = url },
        .headers = .{ .user_agent = user_agent },
        .response_writer = &guarded.writer,
    }) catch |err| {
        if (guarded.canceled) return error.Canceled;
        if (guarded.disk_failed) return HttpError.DiskWriteFailed;
        return err;
    };
    if (res.status != .ok) {
        return classifyStatusError(res.status);
    }

    guarded.writer.flush() catch {
        if (guarded.canceled) return error.Canceled;
        return HttpError.DiskWriteFailed;
    };
    hashed.writer.flush() catch {
        if (guarded.canceled) return error.Canceled;
        return HttpError.DiskWriteFailed;
    };
    file_writer.interface.flush() catch return HttpError.DiskWriteFailed;

    var sha1_digest: [20]u8 = undefined;
    hashed.hasher.final(&sha1_digest);

    var sha512_digest: ?[64]u8 = null;
    if (guarded.sha512) |*h| {
        var d: [64]u8 = undefined;
        h.final(&d);
        sha512_digest = d;
    }

    return .{
        .sha1 = sha1_digest,
        .sha512 = sha512_digest,
        .bytes = try file.length(io),
    };
}

pub fn downloadFileSha1WithOptions(
    client: *std.http.Client,
    io: std.Io,
    url: []const u8,
    dest_path: []const u8,
    opts: DownloadOptions,
) !Sha1DownloadResult {
    const res = try downloadFileHashesWithOptions(client, io, url, dest_path, false, opts);
    return .{
        .sha1 = res.sha1,
        .bytes = res.bytes,
    };
}

pub fn fetchBytesWithClient(
    client: *std.http.Client,
    allocator: std.mem.Allocator,
    url: []const u8,
) ![]u8 {
    var buffer: [4096]u8 = undefined;
    var limited = LimitedAllocWriter.init(allocator, MAX_MEMORY_FETCH_BYTES, &buffer);
    defer limited.deinit();

    const res = client.fetch(.{
        .location = .{ .url = url },
        .headers = .{ .user_agent = user_agent },
        .response_writer = &limited.writer,
    }) catch |err| {
        if (limited.exceeded) return HttpError.ResponseTooLarge;
        if (limited.oom) return error.OutOfMemory;
        return err;
    };

    if (res.status != .ok) {
        return classifyStatusError(res.status);
    }

    return try limited.toOwnedSlice();
}

pub fn isRetryableFetchError(err: anyerror) bool {
    return switch (err) {
        error.TlsInitializationFailed,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.HostUnreachable,
        error.NetworkUnreachable,
        error.Timeout,
        error.NameServerFailure,
        error.UnknownHostName,
        error.NoAddressReturned,
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.HttpChunkTruncated,
        error.ReadFailed,
        error.WriteFailed,
        HttpError.UnexpectedStatus,
        => true,
        else => false,
    };
}

pub fn fetchBytes(allocator: std.mem.Allocator, io: std.Io, url: []const u8) ![]u8 {
    return fetchBytesWithCancel(allocator, io, url, null);
}

pub fn fetchBytesWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) ![]u8 {
    const retry_delays_ms = [_]i64{ 0, 200, 400 };
    for (retry_delays_ms, 0..) |delay_ms, attempt| {
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Canceled;
        }
        if (delay_ms != 0) try std.Io.sleep(io, .fromMilliseconds(delay_ms), .awake);
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Canceled;
        }
        var client: std.http.Client = .{ .allocator = allocator, .io = io };
        defer client.deinit();
        return fetchBytesWithClient(&client, allocator, url) catch |err| {
            if (cancel_flag) |flag| {
                if (flag.load(.acquire)) return error.Canceled;
            }
            if (attempt + 1 == retry_delays_ms.len or !isRetryableFetchError(err)) return err;
            continue;
        };
    }
    unreachable;
}

fn requestRawOnce(
    allocator: std.mem.Allocator,
    io: std.Io,
    method: std.http.Method,
    url: []const u8,
    payload: ?[]const u8,
    content_type: ?[]const u8,
    extra_headers: []const std.http.Header,
    cancel_flag: ?*const std.atomic.Value(bool),
) !HttpResponse {
    if (cancel_flag) |flag| {
        if (flag.load(.acquire)) return error.Canceled;
    }

    var client: std.http.Client = .{
        .allocator = allocator,
        .io = io,
    };
    defer client.deinit();

    var buffer: [4096]u8 = undefined;
    var limited = LimitedAllocWriter.init(allocator, 8 * 1024 * 1024, &buffer);
    defer limited.deinit();

    const res = client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = payload,
        .headers = .{
            .user_agent = user_agent,
            .content_type = if (content_type) |ct| .{ .override = ct } else .default,
        },
        .extra_headers = extra_headers,
        .keep_alive = false,
        .redirect_behavior = .not_allowed,
        .response_writer = &limited.writer,
    }) catch |err| {
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Canceled;
        }
        if (limited.exceeded) return HttpError.ResponseTooLarge;
        if (limited.oom) return error.OutOfMemory;
        return err;
    };

    return .{
        .status = res.status,
        .body = try limited.toOwnedSlice(),
    };
}

/// Performs an HTTP request with transport retries and cancellation support,
/// returning both the status code and body without failing on non-2xx responses.
pub fn requestRawWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    method: std.http.Method,
    url: []const u8,
    payload: ?[]const u8,
    content_type: ?[]const u8,
    extra_headers: []const std.http.Header,
    cancel_flag: ?*const std.atomic.Value(bool),
) !HttpResponse {
    const retry_delays_ms = [_]i64{ 0, 200, 400 };
    for (retry_delays_ms, 0..) |delay_ms, attempt| {
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Canceled;
        }
        if (delay_ms != 0) {
            try std.Io.sleep(io, .fromMilliseconds(delay_ms), .awake);
            if (cancel_flag) |flag| {
                if (flag.load(.acquire)) return error.Canceled;
            }
        }
        return requestRawOnce(allocator, io, method, url, payload, content_type, extra_headers, cancel_flag) catch |err| {
            if (cancel_flag) |flag| {
                if (flag.load(.acquire)) return error.Canceled;
            }
            if (attempt + 1 == retry_delays_ms.len or !isRetryableFetchError(err)) return err;
            continue;
        };
    }
    unreachable;
}

pub fn requestRaw(
    allocator: std.mem.Allocator,
    io: std.Io,
    method: std.http.Method,
    url: []const u8,
    payload: ?[]const u8,
    content_type: ?[]const u8,
    extra_headers: []const std.http.Header,
) !HttpResponse {
    return requestRawWithCancel(allocator, io, method, url, payload, content_type, extra_headers, null);
}

pub fn postFormWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    form_body: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !HttpResponse {
    return requestRawWithCancel(
        allocator,
        io,
        .POST,
        url,
        form_body,
        "application/x-www-form-urlencoded",
        &.{.{ .name = "Accept", .value = "application/json" }},
        cancel_flag,
    );
}

pub fn postForm(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    form_body: []const u8,
) !HttpResponse {
    return postFormWithCancel(allocator, io, url, form_body, null);
}

pub fn postJsonWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    json_body: []const u8,
    extra_headers: []const std.http.Header,
    cancel_flag: ?*const std.atomic.Value(bool),
) !HttpResponse {
    return requestRawWithCancel(
        allocator,
        io,
        .POST,
        url,
        json_body,
        "application/json",
        extra_headers,
        cancel_flag,
    );
}

pub fn postJson(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    json_body: []const u8,
    extra_headers: []const std.http.Header,
) !HttpResponse {
    return postJsonWithCancel(allocator, io, url, json_body, extra_headers, null);
}

pub fn getWithHeadersWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    extra_headers: []const std.http.Header,
    cancel_flag: ?*const std.atomic.Value(bool),
) !HttpResponse {
    return requestRawWithCancel(allocator, io, .GET, url, null, null, extra_headers, cancel_flag);
}

pub fn getWithHeaders(
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    extra_headers: []const std.http.Header,
) !HttpResponse {
    return getWithHeadersWithCancel(allocator, io, url, extra_headers, null);
}

pub fn resolveRelativeUrl(allocator: std.mem.Allocator, base_url: []const u8, ref: []const u8) ![]u8 {
    if (std.ascii.startsWithIgnoreCase(ref, "https://") or std.ascii.startsWithIgnoreCase(ref, "http://")) {
        return try allocator.dupe(u8, ref);
    }

    const base_uri = try std.Uri.parse(base_url);
    const scheme = base_uri.scheme;

    if (std.mem.startsWith(u8, ref, "//")) {
        return try std.fmt.allocPrint(allocator, "{s}:{s}", .{ scheme, ref });
    }

    const scheme_end = std.mem.indexOf(u8, base_url, "://") orelse return error.InvalidUri;
    const after_scheme = scheme_end + 3;
    const path_start = std.mem.indexOfScalarPos(u8, base_url, after_scheme, '/') orelse base_url.len;
    const origin = base_url[0..path_start];

    if (ref.len == 0) return try allocator.dupe(u8, base_url);
    if (ref[0] == '/') {
        return try std.fmt.allocPrint(allocator, "{s}{s}", .{ origin, ref });
    }

    const base_path = if (path_start < base_url.len) base_url[path_start..] else "/";
    const query_pos = std.mem.indexOfAny(u8, base_path, "?#") orelse base_path.len;
    const clean_path = base_path[0..query_pos];
    const last_slash = std.mem.lastIndexOfScalar(u8, clean_path, '/') orelse 0;
    const dir_prefix = clean_path[0 .. last_slash + 1];

    return try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ origin, dir_prefix, ref });
}

fn isRedirectStatus(status: std.http.Status) bool {
    return status == .moved_permanently or
        status == .found or
        status == .see_other or
        status == .temporary_redirect or
        status == .permanent_redirect;
}

/// Sends GET requests following up to 5 HTTP redirects and returns the final URL
/// together with the first matching response header (e.g. `X-Authlib-Injector-API-Location`).
pub fn probeRedirectAndHeader(
    allocator: std.mem.Allocator,
    io: std.Io,
    start_url: []const u8,
    header_name: []const u8,
) !HeadProbeResult {
    return probeRedirectAndHeaderWithCancel(allocator, io, start_url, header_name, null);
}

fn probeRedirectAndHeaderOnce(
    allocator: std.mem.Allocator,
    io: std.Io,
    start_url: []const u8,
    header_name: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !HeadProbeResult {
    var client: std.http.Client = .{
        .allocator = allocator,
        .io = io,
    };
    defer client.deinit();

    var current_url = try allocator.dupe(u8, start_url);
    errdefer allocator.free(current_url);

    var hops: usize = 0;
    while (hops < 5) : (hops += 1) {
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Canceled;
        }
        const uri = try std.Uri.parse(current_url);
        var req = try client.request(.GET, uri, .{
            .headers = .{ .user_agent = user_agent },
            .keep_alive = false,
            .redirect_behavior = .not_allowed,
        });
        defer req.deinit();

        try req.sendBodiless();
        const resp = try req.receiveHead(&.{});

        var found_header: ?[]u8 = null;
        var it = resp.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, header_name)) {
                found_header = try allocator.dupe(u8, std.mem.trim(u8, h.value, " \t"));
                break;
            }
        }

        if (found_header) |hdr_val| {
            return .{
                .final_url = current_url,
                .header_value = hdr_val,
            };
        }

        if (isRedirectStatus(resp.head.status)) {
            if (resp.head.location) |loc| {
                const next_url = try resolveRelativeUrl(allocator, current_url, loc);
                if (std.ascii.startsWithIgnoreCase(current_url, "https://") and
                    std.ascii.startsWithIgnoreCase(next_url, "http://"))
                {
                    allocator.free(next_url);
                    return HttpError.UnexpectedStatus;
                }
                allocator.free(current_url);
                current_url = next_url;
                continue;
            }
        }

        return .{
            .final_url = current_url,
            .header_value = null,
        };
    }

    return HttpError.TooManyRedirects;
}

pub fn probeRedirectAndHeaderWithCancel(
    allocator: std.mem.Allocator,
    io: std.Io,
    start_url: []const u8,
    header_name: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !HeadProbeResult {
    const retry_delays_ms = [_]i64{ 0, 200, 400 };
    for (retry_delays_ms, 0..) |delay_ms, attempt| {
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Canceled;
        }
        if (delay_ms != 0) {
            try std.Io.sleep(io, .fromMilliseconds(delay_ms), .awake);
            if (cancel_flag) |flag| {
                if (flag.load(.acquire)) return error.Canceled;
            }
        }
        return probeRedirectAndHeaderOnce(allocator, io, start_url, header_name, cancel_flag) catch |err| {
            if (cancel_flag) |flag| {
                if (flag.load(.acquire)) return error.Canceled;
            }
            if (attempt + 1 == retry_delays_ms.len or !isRetryableFetchError(err)) return err;
            continue;
        };
    }
    unreachable;
}

fn writeFileAtomicInternal(
    allocator: std.mem.Allocator,
    io: std.Io,
    dest_path: []const u8,
    data: []const u8,
    private_mode: bool,
) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.Io.Dir.path.dirname(dest_path)) |dir| {
        try cwd.createDirPath(io, dir);
        if (private_mode and @import("builtin").os.tag != .windows and
            std.mem.eql(u8, std.Io.Dir.path.basename(dir), "accounts"))
        {
            // On Linux, opening without iteration can return an O_PATH handle that fchmod rejects.
            const accounts_dir = try cwd.openDir(io, dir, .{ .iterate = true });
            defer accounts_dir.close(io);
            try accounts_dir.setPermissions(io, .fromMode(0o700));
        }
    }

    var rand_bytes: [4]u8 = undefined;
    io.random(&rand_bytes);
    const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.{s}.tmp", .{ dest_path, &rand_hex });
    defer allocator.free(tmp_path);
    errdefer cwd.deleteFile(io, tmp_path) catch {};

    {
        var file = try cwd.createFile(io, tmp_path, .{});
        defer file.close(io);
        if (private_mode and @import("builtin").os.tag != .windows) {
            file.setPermissions(io, .fromMode(0o600)) catch {};
        }
        try file.writeStreamingAll(io, data);
    }
    try cwd.rename(tmp_path, cwd, dest_path, io);
}

pub fn writeFileAtomic(
    allocator: std.mem.Allocator,
    io: std.Io,
    dest_path: []const u8,
    data: []const u8,
) !void {
    try writeFileAtomicInternal(allocator, io, dest_path, data, false);
}

/// Writes sensitive `data` atomically with `0600` POSIX permissions set before rename.
pub fn writeFileAtomicPrivate(
    allocator: std.mem.Allocator,
    io: std.Io,
    dest_path: []const u8,
    data: []const u8,
) !void {
    try writeFileAtomicInternal(allocator, io, dest_path, data, true);
}

test "LimitedAllocWriter enforces max_bytes while streaming" {
    var buffer: [2]u8 = undefined;
    var w = LimitedAllocWriter.init(std.testing.allocator, 8, &buffer);
    defer w.deinit();

    try w.writer.writeAll("12345");
    try w.writer.writeAll("678");
    try std.testing.expectError(error.WriteFailed, w.writer.writeAll("901"));
    try std.testing.expect(w.exceeded);

    const owned = try w.toOwnedSlice();
    defer std.testing.allocator.free(owned);
    try std.testing.expectEqualStrings("12345678", owned);
}

test "LimitedAllocWriter flushes directly buffered HTTP body bytes" {
    var buffer: [8]u8 = undefined;
    var w = LimitedAllocWriter.init(std.testing.allocator, 3, &buffer);
    defer w.deinit();
    try w.writer.writeAll("abc");
    const raw = try w.toOwnedSlice();
    defer std.testing.allocator.free(raw);
    try std.testing.expectEqualStrings("abc", raw);

    try w.writer.writeAll("abcd");
    try std.testing.expectError(HttpError.ResponseTooLarge, w.toOwnedSlice());
}

test "CancelProgressWriter aborts immediately when canceled" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();

    var flag = std.atomic.Value(bool).init(false);
    var cpw_buf: [64]u8 = undefined;
    var cpw = CancelProgressWriter.init(&out.writer, .{ .cancel_flag = &flag }, &cpw_buf);

    try cpw.writer.writeAll("abc");
    try cpw.writer.flush();
    flag.store(true, .release);
    try cpw.writer.writeAll("def");
    try std.testing.expectError(error.WriteFailed, cpw.writer.flush());
    try std.testing.expect(cpw.canceled);
    try std.testing.expectEqualStrings("abc", out.written());
}

test "resolveRelativeUrl handles absolute, root-relative, scheme-relative and relative paths" {
    const a = std.testing.allocator;

    const url1 = try resolveRelativeUrl(a, "https://ely.by/login", "/api/authlib-injector");
    defer a.free(url1);
    try std.testing.expectEqualStrings("https://ely.by/api/authlib-injector", url1);

    const url2 = try resolveRelativeUrl(a, "https://ely.by", "https://account.ely.by/api/authlib-injector");
    defer a.free(url2);
    try std.testing.expectEqualStrings("https://account.ely.by/api/authlib-injector", url2);

    const url3 = try resolveRelativeUrl(a, "https://ely.by", "//account.ely.by/api/authlib-injector");
    defer a.free(url3);
    try std.testing.expectEqualStrings("https://account.ely.by/api/authlib-injector", url3);

    const url4 = try resolveRelativeUrl(a, "https://skin.example.com/auth/index", "yggdrasil");
    defer a.free(url4);
    try std.testing.expectEqualStrings("https://skin.example.com/auth/yggdrasil", url4);

    const url5 = try resolveRelativeUrl(a, "https://ely.by", "HTTPS://account.ely.by/api");
    defer a.free(url5);
    try std.testing.expectEqualStrings("HTTPS://account.ely.by/api", url5);
}

test "metadata GET retries transport failures and transient HTTP statuses" {
    try std.testing.expect(isRetryableFetchError(error.TlsInitializationFailed));
    try std.testing.expect(isRetryableFetchError(error.HttpConnectionClosing));
    try std.testing.expect(isRetryableFetchError(classifyStatusError(.too_many_requests)));
    try std.testing.expect(isRetryableFetchError(classifyStatusError(.service_unavailable)));
    try std.testing.expect(!isRetryableFetchError(classifyStatusError(.not_found)));
    try std.testing.expect(!isRetryableFetchError(error.Canceled));
    try std.testing.expect(!isRetryableFetchError(error.ResponseTooLarge));
    try std.testing.expect(!isRetryableFetchError(error.OutOfMemory));
    try std.testing.expect(!isRetryableFetchError(HttpError.DiskWriteFailed));
}
