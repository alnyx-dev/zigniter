const std = @import("std");
const mojang = @import("mojang.zig");
const http = @import("http.zig");

pub const Kind = enum { fabric, quilt, forge, neoforge };

pub const Version = struct {
    version: []const u8,
    stable: bool,
};

pub const Installed = struct {
    id: []const u8,
    loader_version: []const u8,

    pub fn deinit(self: Installed, a: std.mem.Allocator) void {
        a.free(self.id);
        a.free(self.loader_version);
    }
};

pub fn preferNewest(_: void, lhs: Version, rhs: Version) bool {
    if (lhs.stable != rhs.stable) return lhs.stable;
    return compareVersions(lhs.version, rhs.version) == .gt;
}

fn compareVersions(lhs: []const u8, rhs: []const u8) std.math.Order {
    var l: usize = 0;
    var r: usize = 0;
    while (l < lhs.len and r < rhs.len) {
        if (std.ascii.isDigit(lhs[l]) and std.ascii.isDigit(rhs[r])) {
            const l_start = l;
            const r_start = r;
            while (l < lhs.len and std.ascii.isDigit(lhs[l])) : (l += 1) {}
            while (r < rhs.len and std.ascii.isDigit(rhs[r])) : (r += 1) {}
            const l_digits = std.mem.trimStart(u8, lhs[l_start..l], "0");
            const r_digits = std.mem.trimStart(u8, rhs[r_start..r], "0");
            const length_order = std.math.order(l_digits.len, r_digits.len);
            if (length_order != .eq) return length_order;
            const digit_order = std.mem.order(u8, l_digits, r_digits);
            if (digit_order != .eq) return digit_order;
        } else {
            const order = std.math.order(lhs[l], rhs[r]);
            if (order != .eq) return order;
            l += 1;
            r += 1;
        }
    }
    const l_rem = lhs.len - l;
    const r_rem = rhs.len - r;
    if (l_rem == 0 and r_rem == 0) return .eq;
    if (l_rem == 0) return if (rhs[r] == '-') .gt else .lt;
    if (r_rem == 0) return if (lhs[l] == '-') .lt else .gt;
    return std.math.order(l_rem, r_rem);
}

test "compareVersions orders final releases above prereleases" {
    try std.testing.expectEqual(std.math.Order.gt, compareVersions("1.0.0", "1.0.0-beta.1"));
    try std.testing.expectEqual(std.math.Order.lt, compareVersions("1.0.0-beta.1", "1.0.0"));
    try std.testing.expectEqual(std.math.Order.gt, compareVersions("1.0.0.1", "1.0.0"));
}

pub fn validateProfile(profile: mojang.VersionMeta, game_version: []const u8) !void {
    if (!mojang.isSafeVersionId(profile.id) or !mojang.isSafeVersionId(game_version)) return error.UnsafePath;
    const main_class = profile.mainClass orelse return error.InvalidLoaderProfile;
    if (!std.ascii.eqlIgnoreCase(profile.id, game_version) and
        std.mem.eql(u8, profile.inheritsFrom orelse "", game_version) and
        main_class.len != 0) return;
    return error.InvalidLoaderProfile;
}

pub fn saveProfile(a: std.mem.Allocator, io: std.Io, root: []const u8, id: []const u8, raw: []const u8) !void {
    if (!mojang.isSafeVersionId(id)) return error.UnsafePath;
    const path = try std.fmt.allocPrint(a, "{s}/versions/{s}/{s}.json", .{ root, id, id });
    defer a.free(path);
    try http.writeFileAtomic(a, io, path, raw);
}

pub fn encodeSegment(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(a);
    for (raw) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~", c) != null) {
            try encoded.append(a, c);
        } else {
            const hex = std.fmt.bytesToHex([1]u8{c}, .upper);
            try encoded.appendSlice(a, &.{ '%', hex[0], hex[1] });
        }
    }
    return encoded.toOwnedSlice(a);
}
